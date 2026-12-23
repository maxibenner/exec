//! One splice, one unified hunk. Never materialize either version of the file.
use super::{
    ToolContext,
    workspace::{Input, io_error},
};
use crate::{Result, core::new_id};
use std::{
    fs::{self, File, OpenOptions},
    io::{self, BufWriter, Write},
    ops::Range,
    os::unix::fs::OpenOptionsExt,
    path::PathBuf,
};
use tokio_util::sync::CancellationToken;

pub(super) struct Patch {
    pub before: Input,
    pub replaced: Range<u64>,
    pub insert: Input,
}

impl Patch {
    /// Stream either the complete edited file or just the affected lines.
    pub fn write(
        &self,
        range: Range<u64>,
        out: &mut impl Write,
        cancel: &CancellationToken,
        path: &std::path::Path,
    ) -> Result<()> {
        for (input, part) in [
            (&self.before, range.start..self.replaced.start),
            (&self.insert, 0..self.insert.len()),
            (&self.before, self.replaced.end..range.end),
        ] {
            input.visit(part, cancel, |bytes| {
                out.write_all(bytes).map_err(io_error("Write", path))?;
                Ok(true)
            })?;
        }
        Ok(())
    }

    pub fn review(&self, context: &ToolContext, label: &str) -> Result<Review> {
        let cancel = &context.cancel;
        let mut preceding = 0;
        let mut start = 0;
        let mut offset = 0;
        self.before.visit(0..self.replaced.start, cancel, |buf| {
            for (i, b) in buf.iter().enumerate() {
                if *b == b'\n' {
                    preceding += 1u64;
                    start = offset + i as u64 + 1;
                }
            }
            offset += buf.len() as u64;
            Ok(true)
        })?;
        let count = |input: &Input, part: Range<u64>| -> Result<(u64, bool)> {
            let mut lines = 0;
            let mut partial = self.replaced.start > start;
            input.visit(part, cancel, |buf| {
                lines += buf.iter().filter(|&&b| b == b'\n').count() as u64;
                partial = !buf.ends_with(b"\n");
                Ok(true)
            })?;
            Ok((lines, partial))
        };
        let (mut removed, old_partial) = count(&self.before, self.replaced.clone())?;
        let (mut added, new_partial) = count(&self.insert, 0..self.insert.len())?;
        // Only include the common suffix when a changed line continues
        // beyond the splice. An adjacent, untouched line may itself be huge.
        let mut end = self.replaced.end;
        if old_partial || new_partial {
            self.before.visit(end..self.before.len(), cancel, |buf| {
                if let Some(i) = buf.iter().position(|&b| b == b'\n') {
                    end += i as u64 + 1;
                    return Ok(false);
                }
                end += buf.len() as u64;
                Ok(true)
            })?;
            removed += u64::from(old_partial || end > self.replaced.end);
            added += u64::from(new_partial || end > self.replaced.end);
        }
        let mut review = Review::new(context);
        let path = review.path.clone();
        let error = || io_error("Write review", &path);
        writeln!(
            review,
            "--- {:?}\n+++ {:?}\n@@ -{},{} +{},{} @@",
            format!("a/{label}"),
            format!("b/{label}"),
            preceding + u64::from(removed > 0),
            removed,
            preceding + u64::from(added > 0),
            added
        )
        .map_err(error())?;
        let mut lines = Lines {
            out: &mut review,
            prefix: b'-',
            first: true,
        };
        self.before.visit(start..end, cancel, |buf| {
            lines.write_all(buf).map_err(error())?;
            Ok(true)
        })?;
        lines.finish().map_err(error())?;
        lines.prefix = b'+';
        self.write(start..end, &mut lines, cancel, &path)?;
        lines.finish().map_err(error())?;
        review.flush().map_err(error())?;
        Ok(review)
    }
}

struct Lines<'a> {
    out: &'a mut Review,
    prefix: u8,
    first: bool,
}
impl Lines<'_> {
    fn finish(&mut self) -> io::Result<()> {
        if !self.first {
            self.out.write_all(b"\n\\ No newline at end of file\n")?;
            self.first = true;
        }
        Ok(())
    }
}
impl Write for Lines<'_> {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        for line in buf.split_inclusive(|&b| b == b'\n') {
            if self.first {
                self.out.write_all(&[self.prefix])?;
            }
            self.out.write_all(line)?;
            self.first = line.ends_with(b"\n");
        }
        Ok(buf.len())
    }
    fn flush(&mut self) -> io::Result<()> {
        self.out.flush()
    }
}

/// The session file exists only when the complete review would not fit in
/// the inline preview. Denied, interrupted and stale proposals clean it up.
pub(super) struct Review {
    preview: Vec<u8>,
    path: PathBuf,
    full: Option<BufWriter<File>>,
    keep: bool,
}
impl Review {
    fn new(context: &ToolContext) -> Self {
        let dir = if context.session_dir.is_absolute() {
            &context.session_dir
        } else {
            context.cwd()
        };
        Self {
            preview: vec![],
            path: dir.join(format!(".review-{}.diff", new_id())),
            full: None,
            keep: false,
        }
    }
    pub fn summary(&self, context: &ToolContext) -> (String, bool) {
        use base64::{Engine, engine::general_purpose::STANDARD};
        let mut diff = match std::str::from_utf8(&self.preview) {
            Ok(text) if !text.contains('\0') => text.to_owned(),
            Err(error) if self.full.is_some() && error.error_len().is_none() => {
                String::from_utf8_lossy(&self.preview[..error.valid_up_to()]).into_owned()
            }
            _ => format!("Binary diff (base64):\n{}", STANDARD.encode(&self.preview)),
        };
        if self.full.is_some() {
            diff.push_str(&format!(
                "\n[Preview only; not a complete patch. Full diff: {}]\n",
                context.portable_path(&self.path)
            ));
        }
        (diff, self.full.is_some())
    }
    pub fn full_path(&self) -> Option<&std::path::Path> {
        self.full.as_ref().map(|_| self.path.as_path())
    }
    pub fn retain(&mut self) {
        self.keep = true;
    }
}
impl Write for Review {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        const INLINE: usize = 32 * 1024;
        if self.full.is_none() {
            let keep = (INLINE - self.preview.len()).min(buf.len());
            self.preview.extend_from_slice(&buf[..keep]);
            if keep == buf.len() {
                return Ok(keep);
            }
            let file = OpenOptions::new()
                .write(true)
                .create_new(true)
                .mode(0o600)
                .open(&self.path)?;
            let writer = self.full.insert(BufWriter::new(file));
            writer.write_all(&self.preview)?;
            writer.write_all(&buf[keep..])?;
        } else if let Some(writer) = &mut self.full {
            writer.write_all(buf)?;
        }
        Ok(buf.len())
    }
    fn flush(&mut self) -> io::Result<()> {
        if let Some(file) = &mut self.full {
            file.flush()?;
        }
        Ok(())
    }
}
impl Drop for Review {
    fn drop(&mut self) {
        if self.full.is_some() && !self.keep {
            let _ = fs::remove_file(&self.path);
        }
    }
}
