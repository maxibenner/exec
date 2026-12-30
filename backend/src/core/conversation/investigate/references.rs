//! The catalog is private to one investigation. It contains no call arguments or result bodies.
use super::*;
use std::fmt::Write;

const WINDOW: usize = 128;
const HANDLES: [&str; 8] = ["R1", "R2", "R3", "R4", "R5", "R6", "R7", "R8"];
const MAX_REFERENCED: usize = 4;
const FOOTER: &str = "Exec-Result-Refs:";

#[derive(serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct InvestigationAnswer {
    pub(crate) answer: String,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub(super) referenced_results: Vec<String>,
}

pub(super) struct Candidate {
    plan: String,
    result: String,
    tool: String,
}

/// The settled prefix has contiguous, ordered batches. Capture only IDs and allowlisted
/// names under the snapshot lock. In particular, do not keep another copy of history.
pub(super) fn candidates(history: &[Message]) -> Vec<Candidate> {
    let mut cards = Vec::new();
    for (i, message) in history.iter().enumerate().rev().take(WINDOW) {
        let Message::Assistant {
            id,
            calls,
            status: MessageStatus::Completed,
            ..
        } = message
        else {
            continue;
        };
        for (offset, call) in calls.iter().enumerate().rev() {
            let Some(Message::Tool {
                id: result,
                call_id,
                outcome: ToolOutcome::Completed,
                details,
                ..
            }) = history.get(i + 1 + offset)
            else {
                continue;
            };
            if call_id == &call.id
                && matches!(
                    (call.name.as_str(), details),
                    ("read_file" | "shell" | "list_files" | "search_text", None)
                        | ("edit_file", None | Some(ToolDetails::Edit { .. }))
                        | ("web_search", None | Some(ToolDetails::Search { .. }))
                        | ("fetch_content", None | Some(ToolDetails::Page { .. }))
                )
            {
                cards.push(Candidate {
                    plan: id.clone(),
                    result: result.clone(),
                    tool: call.name.clone(),
                });
                if cards.len() == HANDLES.len() {
                    return cards;
                }
            }
        }
    }
    cards
}

/// Use the same adapter projection already computed for image resolution. Both halves
/// must survive; a summary mentioning a call isn't authority to display its card.
pub(super) fn offer(
    request: &mut ProviderRequest,
    visible: &[usize],
    cards: Vec<Candidate>,
) -> Vec<String> {
    if cards.is_empty() {
        return vec![];
    }
    let mut result_number = 0;
    let positions: HashMap<_, _> = visible
        .iter()
        .rev()
        .take(WINDOW)
        .map(|&i| {
            if matches!(request.messages[i], ContextMessage::Tool { .. }) {
                result_number += 1
            }
            (request.message_ids[i].as_str(), result_number)
        })
        .collect();
    let mut offered = Vec::new();
    for card in cards {
        let Some(number) = positions.get(card.result.as_str()) else {
            continue;
        };
        if !positions.contains_key(card.plan.as_str()) {
            continue;
        }
        if offered.is_empty() {
            write!(request.instructions, "\n\nIf displaying existing result cards would help, optionally append a final unindented line outside code, e.g. `{FOOTER} R1`, with up to {MAX_REFERENCED} space-separated handles in display order. Answer fully in Markdown even without cards. Available cards (result 1 is the newest tool result before the investigation question):").unwrap();
        }
        write!(
            request.instructions,
            "\n{}: {} (result {number})",
            HANDLES[offered.len()],
            card.tool
        )
        .unwrap();
        offered.push(card.result);
    }
    offered
}

// A final marker in a fenced example (including an unclosed fence) is answer text.
fn in_fence(text: &str) -> bool {
    let mut open = None;
    for line in text.split(['\r', '\n']) {
        let content = line.trim_start_matches(' ');
        if line.len() - content.len() > 3 {
            continue;
        }
        let Some(&mark @ (b'`' | b'~')) = content.as_bytes().first() else {
            continue;
        };
        let len = content.bytes().take_while(|&b| b == mark).count();
        if len < 3 {
            continue;
        }
        match open {
            Some((m, n))
                if m == mark && len >= n && content[len..].trim_matches([' ', '\t']).is_empty() =>
            {
                open = None
            }
            None if mark == b'~' || !content[len..].contains('`') => open = Some((mark, len)),
            _ => {}
        }
    }
    open.is_some()
}

// All or nothing: resolve exact offered handles, never a model-supplied ID.
fn resolve(handles: &str, offered: &[String]) -> Option<Vec<String>> {
    let mut ids = Vec::new();
    for handle in handles.split_ascii_whitespace() {
        let index = HANDLES.iter().position(|&h| h == handle)?;
        let id = offered.get(index)?;
        if !ids.contains(id) {
            if ids.len() == MAX_REFERENCED {
                return None;
            }
            ids.push(id.clone());
        }
    }
    Some(ids)
}

pub(super) fn finish(mut answer: String, offered: &[String]) -> Result<InvestigationAnswer> {
    let mut refs = Vec::new();
    if !offered.is_empty() {
        let end = answer.trim_end_matches(['\r', '\n', ' ', '\t']);
        let (body, line) = end.rsplit_once(['\r', '\n']).unwrap_or(("", end));
        if let Some(handles) = line.strip_prefix(FOOTER)
            && (handles.is_empty() || handles.starts_with(' '))
            && !in_fence(body)
        {
            let body = body.trim_end_matches(['\r', '\n']);
            if body.trim().is_empty() {
                return Err(Error::Provider(ProviderFailure::MalformedResponse));
            }
            refs = resolve(handles, offered).unwrap_or_default();
            answer.truncate(body.len());
        }
    }
    Ok(InvestigationAnswer {
        answer,
        referenced_results: refs,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn invalid_metadata_does_not_grant_cards_or_swallow_the_answer() {
        let offered = [(); 5].map(|_| new_id());
        for invalid in ["R1 R6", "R01", "R1,R2", &offered[2], "R1 R2 R3 R4 R5"] {
            let response = finish(
                format!("  **Answer**  \r\n\r\n{FOOTER} {invalid}\r\n"),
                &offered,
            )
            .unwrap();
            assert_eq!(response.answer, "  **Answer**  ");
            assert!(response.referenced_results.is_empty());
        }
        assert!(finish(format!("{FOOTER} R1"), &offered).is_err());
    }

    #[test]
    fn interpret_only_a_top_level_terminal_footer_when_handles_were_offered() {
        let offered = [new_id()];
        for plain in [
            "````\n```\nExec-Result-Refs: R1",
            "~~~text\nExec-Result-Refs: R1\n~~~",
            "example\r```\r```\u{a0}\nExec-Result-Refs: R1",
            "answer\nExec-Result-Refs:R1",
            "answer\n    Exec-Result-Refs: R1",
            "answer\nExec-Result-Refs: R1\nmore\n",
        ] {
            let response = finish(plain.into(), &offered).unwrap();
            assert_eq!(response.answer, plain);
            assert!(response.referenced_results.is_empty());
        }
        let text = "```\nexample\n```\nExec-Result-Refs: R1";
        assert_eq!(finish(text.into(), &[]).unwrap().answer, text);
        assert_eq!(
            finish(text.into(), &offered).unwrap().referenced_results,
            offered
        );
    }
}
