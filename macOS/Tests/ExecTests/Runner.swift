import AppKit
import Foundation

@main struct TestRunner {
    private static func matchesFilter(_ name: String) -> Bool {
        let arguments = CommandLine.arguments
        if let index = arguments.firstIndex(of: "--exclude-filter"), index + 1 < arguments.count,
           name.localizedCaseInsensitiveContains(arguments[index + 1]) { return false }
        guard let index = arguments.firstIndex(of: "--filter"), index + 1 < arguments.count else { return true }
        return name.localizedCaseInsensitiveContains(arguments[index + 1])
    }
    // Keep run() in a synchronous entry point: AppKit marks it noasync. The
    // default suite is unchanged; only this isolated process owns an app loop.
    @MainActor private static func runComposerEvents() {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.regular)
        // A missing mouse-up could otherwise strand AppKit's tracking loop.
        DispatchQueue.global().asyncAfter(deadline: .now() + 60) {
            FileHandle.standardError.write(Data("FAIL composer events: 60-second timeout\n".utf8))
            exit(1)
        }
        Task { @MainActor in
            let allChecks: [(String, @MainActor () async throws -> Void)] = [
                ("Image gallery arrow keys stay inside the popup and Escape restores focus", { try await MediaPopupPaneTests().galleryAcceptsArrowKeysAndRestoresFocus() }),
                ("Media preview stops below the header and leaves the sidebar interactive", { try await MediaPopupPaneTests().previewStaysInDetail() }),
                ("Investigation card follows the mounted conversation on switch", { try await InvestigationIntegrationTests().cardFollowsMountedConversation() }),
                ("Investigation selection menu and native text interaction", { try await LinkedTextInvestigationTests().selectionMenuAndNativeInteraction() }),
                ("Live illustration stays active during image expansion", { try await LiveIllustrationTests().liveChartSurvivesPopup(investigate: false) }),
                ("Live illustration stays active during Investigate", { try await LiveIllustrationTests().liveChartSurvivesPopup(investigate: true) }),
                ("Live illustration focused session and viewport control execution", { try await LiveIllustrationTests().nativeFocusAndViewport() }),
                ("Live illustration only runs in the selected owned row", { try await LiveIllustrationTests().nativeRowOwnership() }),
                ("Published HTML illustration remounts after conversation selection", { try await LiveIllustrationTests().publishedHTMLRemountsAfterSessionSelection() }),
                ("Live illustration fits a delayed map across width changes and remount", { try await LiveIllustrationTests().delayedMapFitsAcrossWidthAndRemount() }),
                ("Live illustration forwards the capped map's wheel to the transcript", { try await VisualWheelTests().routesInlineEvents(verifiedLive: true) }),
                ("Show file routes native wheel and click events", { try await VisualWheelTests().routesInlineEvents() }),
                ("System Prompt keeps its viewport and saves only on click", { try await SettingsWindowLayoutTests().systemPromptSavesOnlyOnClickAndKeepsItsViewport() }),
                ("Fork native event routing control", {
                    try await ForkComposerRoutingTests().postedKeysFollowTheKeyWindow()
                }),
                ("Forked composers focus, select and replace through native events", {
                    try await SidebarCreationTests().forkFocusesMountedComposerAfterNavigation()
                }),
                ("Choose model opens the composer model picker without changing the draft", {
                    try await ComposerEventTests().chooseModelPromptOpensPickerAndPreservesDraft()
                }),
                ("Composer footer pickers support clicks, hover and keyboard selection", {
                    try await ComposerEventTests().footerPickersAndSlashCommandsShareMouseAndKeyboardSelection()
                }),
                ("Composer survives a dismantled temporary replacement", {
                    try await ComposerEventTests().survivingEditorResumesAfterTemporaryReplacement()
                }),
                ("Composer real-event blur/refocus, subsequent clicks and explicit focus", {
                    try await ComposerEventTests().realBlurAndRefocusPreserveSelectionAndViewport()
                }),
                ("Composer first-refocus drag selects and replaces text", {
                    try await ComposerEventTests().firstRefocusDragSelectsAndReplacesText()
                }),
                ("Composer remount restores selection and text-anchored viewport", {
                    try await ComposerEventTests().remountRestoresSelectionAndViewportAfterLayout()
                }),
                ("Composer stale snapshots cannot cross drafts or sessions", {
                    try await ComposerEventTests().changedDraftAndSessionDoNotReuseSnapshot()
                }),
                ("Native scrollbar actions preserve reader intent across styles", {
                    try await TranscriptScrollerTests().nativeActionsPreserveReaderIntentAcrossStyles()
                }),
                ("Session rename dialogs repeatedly select the current title", {
                    try await SessionRenameTests().repeatedRenamesSelectTheCurrentTitle()
                }),
                ("Sidebar context clicks cover parents without stealing child menus", {
                    try await SidebarContextMenuTests().parentAndChildHitTargetsStayScoped()
                }),
                ("Window geometry observes only the visible normal main window", {
                    try await MainWindowGeometryTests().observesOnlyVisibleNormalMainWindow()
                })
            ]
            let checks = allChecks.filter { matchesFilter($0.0) }
            var failures = 0
            for (name, check) in checks {
                do { try await check(); print("PASS \(name)") }
                catch {
                    failures += 1
                    FileHandle.standardError.write(Data("FAIL \(name): \(error)\n".utf8))
                }
            }
            print("\(checks.count - failures)/\(checks.count) composer event checks passed.")
            exit(failures == 0 ? 0 : 1)
        }
        NSApp.run()
    }

    @MainActor static func main() async {
        if CommandLine.arguments.contains("--composer-events") {
            runComposerEvents()
            return
        }
        if CommandLine.arguments.contains("--quit-appkit") {
            QuitLifecycleTests.runAppKitProbe()
            return
        }
        let quitChecks: [(String, @MainActor () async throws -> Void)] = [
            ("Quit retains copy and awaits backend shutdown", { try await AgentIntegrationTests().quitWaitsForBackendAndPreservesCopy() }),
            ("Idle and detached drafts require explicit Quit loss confirmation", { try await QuitDraftTests().idleAndDetachedDraftsRequireExplicitLossConfirmation() }),
            ("Command-Q awaits shutdown without blocking AppKit", { try await QuitLifecycleTests().commandQuitAwaitsShutdown() })
        ]
        let allChecks: [(String, @MainActor () async throws -> Void)] = [
            ("Investigation controller discards closed answers and late replies", { try await InvestigationControllerTests().run() }),
            ("Investigation continuation forks without mutating the source", { try await SessionForkTests().investigationContinuesInAnIndependentSession() }),
            ("Investigation routing reaches mounted transcript surfaces", { try await InvestigationRoutingTests().routesMountedText() }),
            ("Investigation stays independent of a busy parent and discards dismissed answers", { try await InvestigationIntegrationTests().busySessionRequestAndDismiss() }),
            ("Syntax highlighting metadata excludes prose and labels", { try CodeSyntaxTests().metadataKeepsCodeSeparateFromProseAndLabels() }),
            ("Syntax highlighting changes display colors without storage or geometry edits", { try await CodeSyntaxTests().highlightingChangesOnlyDisplayColors() }),
            ("Syntax highlighting preserves streamed selection and rejects reused-view results", { try await CodeSyntaxTests().streamedCodeAndReuseRejectOldColors() }),
            ("Welcome onboarding only opens automatically without a provider", { try await OnboardingTests().launchWaitsForProviderStateAndChecksOnlyOnce() }),
            ("Welcome onboarding requires a provider and cannot be skipped", { try await OnboardingTests().requiresConnectionAndCompletion() }),
            ("Browser Connect retry replaces a slow challenge and reports only the current error", { try await BrowserConnectRetryTests().replacesSlowChallengeAndReportsCurrentError() }),
            ("Browser Connect retry switches provider or keeps an account that already completed", { try await BrowserConnectRetryTests().switchesProviderOrKeepsCompletedAccount() }),
            ("Provider accounts add, rename and reconnect without changing model routing", { try await ProviderAdditionTests().namedAccountsKeepModelRouting() }),
            ("Provider accounts appear only after successful OAuth and report separate usage", { try await ProviderAdditionTests().browserAccountsWaitForCompletion() }),
            ("Provider addition preserves running and saving sessions without replacing credentials", { try await ProviderAdditionTests().addsOnlyADisconnectedProviderWhileRunningOrSaving() }),
            ("Provider removal cancellation has no effects and bounds duplicates", { try await ProviderRemovalTests().confirmationCancellationHasNoEffectsAndDuplicatesAreBounded() }),
            ("Provider removal preserves history and permits another model", { try await ProviderRemovalTests().confirmedRemovalDiscardsOnlyAffectedQueuedWorkAndAllowsModelChange() }),
            ("Provider removal leaves unrelated running sessions alone", { try await ProviderRemovalTests().unrelatedRunningSessionsDoNotPromptOrStop() }),
            ("Thinking immediately shows only the active shell description and preserves continuity", { try ThinkingIndicatorTests().activeShellContinuity() }),
            ("Thinking labels illustration drafting and execution without a tool row", { try await ThinkingIndicatorTests().illustrationIsOnlyLiveActivity() }),
            ("Thinking footer follows response gaps and terminal states", { try ThinkingIndicatorTests().responseActivity() }),
            ("Reasoning follows the Atlantis paragraph, argument generation, active edit and completion", { try await ThinkingIndicatorTests().observesArgumentsAfterAtlantisParagraph() }),
            ("Reasoning never appears from text silence or a brief argument phase", { try await ThinkingIndicatorTests().silenceAndBriefArgumentsStayHidden() }),
            ("Thinking footer belongs to transcript geometry", { try await ThinkingIndicatorTests().documentFooter() }),
            ("Thinking skips whitespace-only steps without changing streamed Markdown", { try ThinkingIndicatorTests().whitespaceOnlySteps() }),
            ("Thinking timing follows background session observation", { try await ThinkingIndicatorTests().backgroundObservation() }),
            ("Thinking delay survives navigation and cancels on activity or teardown", { try await ThinkingIndicatorTests().delayLifecycle() }),
            ("Single-line and wrapped sidebar titles use consistent padding", { try SidebarTitleLayoutTests().singleAndWrappedTitlesUseTheSamePadding() }),
            ("Startup counts zero, one and multiple sessions", { try StartupSessionCountTests().countsZeroOneAndMultipleSessions() }),
            ("Startup ignores children and invalid files", { try StartupSessionCountTests().ignoresChildrenAndInvalidFiles() }),
            ("Sidebar preferences default closed without inferring a choice", { try SidebarVisibilityPreferenceTests().defaultsClosedWithoutSavingAnInferredChoice() }),
            ("Sidebar preferences round-trip open and closed in isolation", { try SidebarVisibilityPreferenceTests().roundTripsOpenAndClosedWithoutChangingOtherPreferences() }),
            ("Native sidebar observation publishes attached changes once", { try await SidebarVisibilityTests().nativeObservationPublishesOnlyAttachedChangesOnce() }),
            ("Sidebar visibility is set before ordering the window front", { try await SidebarVisibilityTests().appliesInitialVisibilityBeforeOrderingWindowFront() }),
            ("Sidebar toggles survive content, count and focus changes", { try await SidebarVisibilityTests().nativeToggleSurvivesContentCountAndFocusChanges() }),
            ("Native sidebar toggles persist across window remounts", { try await SidebarVisibilityTests().nativeTogglesPersistAcrossWindowRemounts() }),
            ("Sidebar reveal requests respect subsequent manual close", { try await SidebarVisibilityTests().revealRequestsOpenOnceAndRespectSubsequentManualClose() }),
            ("Sidebar unread completion deduplicates resident and catalog reads", { try await SidebarUnreadCompletionTests().residentCompletionsAndCatalogEchoes() }),
            ("Sidebar unread completion clears only on successful visits or confirmed removal", { try await SidebarUnreadCompletionTests().catalogCompletionsClearIndependentlyAfterSuccessfulVisit() }),
            ("Sidebar unread completion ignores non-reply terminal operations", { try await SidebarUnreadCompletionTests().nonreplyTerminalsDoNotSetBadges() }),
            ("Session notifications use the correct titles and do not replay foreground or startup history", { try await SessionNotificationTests().backgroundCatalogTransitions() }),
            ("Session notifications distinguish storage failures from successful turns", { try await SessionNotificationTests().storageErrorsAreNotCompletions() }),
            ("Session notifications open the clicked conversation, not the last delivered alert", { try await SessionNotificationTests().onlyClicksOpenTheNotifyingSession() }),
            ("Session notification clicks survive launch and ignore stale targets", { try await SessionNotificationTests().launchClickWaitsForRestore() }),
            ("Navigation completion runs after cleanup and permits reentry", { try await NavigationCompletionTests().successRunsAfterCleanupAndAllowsReentry() }),
            ("Navigation completion never publishes failed opens or forks", { try await NavigationCompletionTests().failuresNeverPublishSuccess() }),
            ("Navigation completion ignores cancellation and superseded requests", { try await NavigationCompletionTests().cancellationAndSupersessionNeverPublishSuccess() }),
            ("Only successful second top-level creation reveals the sidebar", { try await SidebarCreationTests().onlySecondTopLevelCreationRevealsAfterSuccess() }),
            ("Blank creation waits for workspace selection before revealing", { try await SidebarCreationTests().blankWorkspaceCreationRevealsOnlyAfterSelectionAndSave() }),
            ("Providerless New Session honors the picker, disables send and recovers after model selection", { try await SidebarCreationTests().providerlessCreationAndModelRecovery() }),
            ("Providerless New Session reuses a disconnected default model", { try await SidebarCreationTests().providerlessCreationReusesDisconnectedDefault() }),
            ("Failed creation and fork never reveal the sidebar", { try await SidebarCreationTests().failedCreationAndForkNeverReveal() }),
            ("Fork reveals only for the second top-level session", { try await SidebarCreationTests().forkRevealsOnlyForSecondTopLevelSession() }),
            ("Navigation, deletion and catalogs never reveal the sidebar", { try await SidebarCreationTests().navigationDeletionAndCatalogChangesNeverReveal() }),
            ("Intervening catalog changes cannot trigger a second-session reveal", { try await SidebarCreationTests().interveningCatalogChangesDoNotMasqueradeAsSecondCreation() }),
            ("Settings sidebar symbols paint the accent and native selected foreground", { try SettingsSidebarIconTests().nativeSymbolsPaintAccentAndSelectedForeground() }),
            ("Settings sidebar symbols retain native image identity, accent and row contrast", { try SettingsSidebarIconTests().nativeSymbolsRetainIdentityAndAdaptToRowStyle() }),
            ("Settings use an aligned native header and permanent sidebar", { try await SettingsWindowLayoutTests().nativeHeaderKeepsSidebarVisibleAcrossSections() }),
            ("Tool availability queries serialize exact session and default previews", { try await ToolAvailabilityTests().queriesSerializeExactSessionAndDefaultPreviews() }),
            ("Tool availability frontend changes invalidate previews and serialize the canonical ID", { try await ToolAvailabilityTests().frontendChangesInvalidatePreviewsAndSerializeCanonicalID() }),
            ("Tool availability preserves selections and allows programmatic settings changes", { try await ToolAvailabilityTests().unavailableMetadataPreservesSelectionAndAllowsProgrammaticChanges() }),
            ("Tool availability rejects late responses for old models, sessions and frontends", { try await ToolAvailabilityTests().newerQueriesRejectLateResponses() }),
            ("Tool availability cancels reads on disappearance but retains only the same query cache", { try await ToolAvailabilityTests().disappearanceCancelsReadsButRetainsOnlySameQueryCache() }),
            ("Tool availability refresh retains cached statuses and publishes only changes", { try await ToolAvailabilityTests().catalogRefreshRetainsCacheAndPublishesOnlyChangedMetadata() }),
            ("Tool availability default selections retain metadata during refresh without changing existing sessions", { try await ToolAvailabilityTests().defaultSelectionsRetainMetadataDuringRefreshWithoutChangingExistingSessions() }),
            ("Tool availability selector sources keep metadata out of geometry and gate only session rows", { try ToolAvailabilityTests().selectorSourcesKeepMetadataOutOfGeometryAndGateOnlySessionRows() }),
            ("Library initial and legacy tool defaults disable shell", { try await DefaultToolSettingsTests().initialAndLegacyDefaultsDisableShell() }),
            ("Rejected catalog writes allow corrected explicit changes", { try await SessionCatalogRecoveryTests().rejectedWritesDoNotPoisonQueuedOrFutureExplicitChanges() }),
            ("Ambiguous catalog writes recover by reading without replay", { try await SessionCatalogRecoveryTests().ambiguousWritesRequireAuthoritativeReadWithoutReplayingChanges() }),
            ("Library rejections save only newer explicit corrections", { try await ChatLibraryCatalogRecoveryTests().rejectionSavesOnlyNewerExplicitCorrection() }),
            ("Skipped library restores retain their pending catchup", { try await ChatLibraryCatalogRecoveryTests().skippedRestoreKeepsCatchupPending() }),
            ("Unsettled library writes require settled reads without replay", { try await ChatLibraryCatalogRecoveryTests().unsettledWriteRequiresSettledReadWithoutReplay() }),
            ("Explicit all-enabled defaults persist and restore", { try await DefaultToolSettingsTests().explicitAllEnabledPersistsAndRestores() }),
            ("Shared tool defaults only affect future conversations", { try await DefaultToolSettingsTests().sharedDefaultsOnlyAffectFutureConversations() }),
            ("Session tools default enabled and accept all selections", { try await SessionToolSelectionTests().defaultsAndAllToolNames() }),
            ("Session tool snapshots replace selection and support legacy metadata", { try SessionToolSelectionTests().snapshotsReplaceSelectionAndSupportLegacyMetadata() }),
            ("Session tool creation and re-enabling persist through normal saves", { try await SessionToolSelectionTests().creationAndReenablePersistThroughNormalSave() }),
            ("Active tool selections reconcile once at idle", { try await SessionToolSelectionTests().activeSelectionsReconcileAtIdle() }),
            ("Net unchanged tool selections do not write", { try await SessionToolSelectionTests().netUnchangedSelectionDoesNotWrite() }),
            ("Tool selections stay editable and retain changes during saves", { try await SessionToolSelectionTests().selectionsDuringSaveKeepLatestChoice() }),
            ("Failed tool selection saves are not retried", { try await SessionToolSelectionTests().failedSelectionSaveIsNotRetried() }),
            ("Sub-agents cannot change tool selection", { try await SessionToolSelectionTests().childrenCannotToggle() }),
            ("New conversations reset tool selection without changing the source", { try await SessionToolSelectionTests().newConversationsResetSelectionWithoutChangingSource() }),
            ("Session tool catalog preserves names, groups and icons", { try SessionToolCatalogTests().preservesNamesGroupsAndTranscriptIcons() }),
            ("Fork preserves the saved snapshot instead of defaults", { try await SessionForkTests().forkPreservesReturnedSnapshotInsteadOfDefaults() }),
            ("Fork saves pending source configuration before copying", { try await SessionForkTests().forkSavesPendingSourceConfigurationBeforeCopying() }),
            ("Active fork inherits current settings when picker edits are reverted", { try await SessionForkTests().activeForkInheritsCurrentSettingsWhenPickerEditsAreReverted() }),
            ("Active fork copies queued picker settings without saving the source", { try await SessionForkTests().activeForkCopiesQueuedPickerSettingsWithoutSavingSource() }),
            ("Active fork sends explicit clears and leaves them queued for idle", { try await SessionForkTests().activeForkSendsExplicitClearsAndLeavesThemQueuedForIdle() }),
            ("Failed source saves prevent forks without retry", { try await SessionForkTests().failedSourceSavePreventsForkWithoutRetrying() }),
            ("Clear preserves configuration and drafts across observers", { try await SessionClearTests().clearPreservesConfigurationAndLocalDraftAcrossObservers() }),
            ("Clear saves pending configuration before resetting", { try await SessionClearTests().clearPersistsPendingConfigurationBeforeReset() }),
            ("Clear consumes only its unchanged confirmed command draft", { try await SessionClearTests().clearConsumesOnlyUnchangedCommandDraftAfterConfirmation() }),
            ("Failed clear requires read-only recovery without retry", { try await SessionClearTests().failedClearRequiresReadonlyRecoveryWithoutRetry() }),
            ("Failed configuration saves prevent clear without retry", { try await SessionClearTests().failedConfigurationSavePreventsClearWithoutRetry() }),
            ("Clear settles a single pending submission without replay", { try await SessionClearTests().clearWaitsForSingleSubmissionThenResetsWithoutReplay() }),
            ("Active clear cancels before saving pending settings", { try await SessionClearTests().activeClearSavesPendingSettingsOnlyAfterCancellation() }),
            ("Unsaved sessions cannot clear", { try await SessionClearTests().unsavedSessionsCannotClear() }),
            ("Active sessions clear without waiting for idle", { try await SessionClearTests().activeSessionsClearImmediatelyWithoutWaitingForIdle() }),
            ("Incremental delegation retains a hidden result row", { try DelegationProgressTests().projectsIncrementalResultsInOneActiveCard() }),
            ("Delegation preserves hidden results through cleanup", { try DelegationProgressTests().preservesResultsThroughCleanupFailureAndDisclosureChanges() }),
            ("Delegation sync replaces results without replaying work", { try await DelegationProgressTests().syncReplacesPartialAndFinalResultsWithoutReplayingWork() }),
            ("Live illustration manifests bind to verified HTML results", { try VisualResultTests().liveSourcesRequireVerifiedHTMLPublication() }),
            ("Live illustration static and periodic cadence", { try await IllustrationSchedulerTests().staticAndLiveCadence() }),
            ("Live illustration cancelled work and failure recovery", { try await IllustrationSchedulerTests().cancellationAndFailureRecovery() }),
            ("Live illustration stream follows exposure", { try await IllustrationSchedulerTests().streamFollowsExposure() }),
            ("Live illustration delivers bounded dashboard samples in order", { try await VisualWidgetSurfaceTests().dashboardStreamKeepsBoundedOrderedSamples() }),
            ("Live illustration stream wire contract", { try await VisualResultTests().illustrationStreamWireContract() }),
            ("Live illustration guest timers stop and restart without hidden execution", { try await VisualWidgetSurfaceTests().guestExecutionSuspendsAndResumes() }),
            ("Live illustration libraries and assets run only in the sealed guest", { try await VisualWidgetSurfaceTests().approvedLibrariesAndAssetsStayInGuest() }),
            ("Live illustration sources push only declared data to the sealed guest", { try await VisualWidgetSurfaceTests().liveSourcesPushOnlyDeclaredDataToSealedGuest() }),
            ("Live illustration inline pixels require a verified image declaration", { try await VisualWidgetSurfaceTests().inlinePixelsRequireVerifiedImageDeclaration() }),
            ("File publication verifies typed source, revision and metadata", { try VisualResultTests().typedPublicationsVerifySourceAndMetadata() }),
            ("File publication hydrates only shown images, never inspection pixels", { try VisualResultTests().onlyShownImageAuthorizesHydration() }),
            ("File publication mounts HTML and SVG inline without native actions", { try await VisualTranscriptTests().publicationsMountAtContentHeightWithoutNativeActions() }),
            ("File publication keeps inline SVG inert", { try await VisualWidgetSurfaceTests().svgStaysAnInertInlineImage() }),
            ("Visual widget only renders verified HTML publications", { try VisualResultTests().onlyVerifiedHTMLPublicationsRender() }),
            ("Visual widget runs authored documents with sandboxed parser lifecycle", { try await VisualWidgetSurfaceTests().authoredDocumentRunsWithPolicyAndParserLifecycle() }),
            ("Visual widget applies overridable native HTML defaults", { try await VisualWidgetSurfaceTests().semanticDefaultsYieldToAuthorStyles() }),
            ("Visual widget preserves page transparency and authored colors", { try await VisualWidgetSurfaceTests().unpaintedCanvasPreservesTransparency() }),
            ("Visual widget restores fitted geometry without retaining the renderer", { try await VisualTranscriptTests().remountedIllustrationStartsFitted() }),
            ("Visual widget tracks a continuous column resize", { try await VisualTranscriptTests().rowTracksContinuousWidthChanges() }),
            ("Visual widget first reveals at its fitted height", { try await VisualWidgetSurfaceTests().fittedRowRevealsAtMeasuredHeight() }),
            ("Satellite first paint waits for initial image delivery", { try await VisualWidgetSurfaceTests().initialSatellitePaint(unavailable: false) }),
            ("Satellite first paint waits for a source-backed map layer after pause and resume", { try await VisualWidgetSurfaceTests().resumedSatelliteMapWaitsForLayer() }),
            ("Satellite first paint waits past the fit watchdog for an unavailable result", { try await VisualWidgetSurfaceTests().initialSatellitePaint(unavailable: true) }),
            ("Satellite first paint does not delay ordinary base maps waiting for live data", { try await VisualWidgetSurfaceTests().baseMapDoesNotWaitForOrdinaryLiveData() }),
            ("Visual widget measures a published grid at its available width", { try await VisualWidgetSurfaceTests().publishedGridMeasuresAtAvailableWidth() }),
            ("Visual widget only renders successful v1 tool results", { try VisualResultTests().onlyCompletedVisualsRender() }),
            ("Visual widget repaints SVG on live accent change", { try await VisualWidgetSurfaceTests().liveAccentChangeRepaintsAuthoredSVG() }),
            ("Visual widget preserves interaction and appearance", { try await VisualWidgetSurfaceTests().interactiveStateSurvivesAppearanceAndReparenting() }),
            ("Visual widget denies connections and subresources", { try await VisualWidgetSurfaceTests().opaqueFrameDeniesConnectionsAndSubresources() }),
            ("Visual widget legacy render errors leave no visible text", { try await VisualWidgetSurfaceTests().legacyRenderErrorClearsVisibleContent() }),
            ("Visual widget dormant and failed surfaces stay blank", { try VisualWidgetSurfaceTests().dormantAndFailedSurfacesStayBlank() }),
            ("Visual widget slots retain a single live owner", { try VisualTranscriptTests().recycledInlineSlotsKeepOneOwner() }),
            ("Visual widget measures fixed and text content in place", { try await VisualWidgetSurfaceTests().measuresFixedAndTextContentInPlace() }),
            ("Visual widget responsive measurement settles", { try await VisualWidgetSurfaceTests().responsiveMeasurementSettlesAndTracksChanges() }),
            ("Visual widget remeasures and recycles its inline transcript row", { try await VisualTranscriptTests().inlineRowRemeasuresAndRecycles() }),
            ("Wait cards preserve inputs and outcomes", { try WaitTests().presentationPreservesInputsAndOutcomes() }),
            ("Wait activity sync preserves pending rows and clears waiting", { try await WaitTests().activityOnlySyncPreservesPendingRowAndClearsWaiting() }),
            ("Resident and catalog waits use existing active-session confirmation", { try await WaitTests().residentAndCatalogWaitsRequireExistingConfirmation() }),
            ("Draft deletion warnings begin above fifteen characters", { try await SessionDeletionTests().draftWarningUsesCharacterCountAboveFifteen() }),
            ("Draft deletion warnings inspect only the target regular session", { try await SessionDeletionTests().draftWarningUsesOnlyTargetRegularSession() }),
            ("Sub-agent drafts never trigger deletion warnings", { try await SessionDeletionTests().subagentDraftsNeverTriggerWarnings() }),
            ("Combined deletion warning cancellation preserves the session family", { try await SessionDeletionTests().combinedWarningCancellationLeavesSessionFamilyUntouched() }),
            ("Automatic cleanup never prompts for long drafts", { try await SessionDeletionTests().automaticCleanupNeverPromptsForLongDrafts() }),
            ("Deletion cancellation preserves running work", { try await SessionDeletionTests().cancellationLeavesRunningWorkUntouched() }),
            ("Deletion retains its target and ignores duplicates", { try await SessionDeletionTests().confirmationKeepsOriginalIDAndIgnoresDuplicateRequests() }),
            ("Deletion detects running descendants", { try await SessionDeletionTests().runningFamilyIncludesNestedAndNonresidentWork() }),
            ("Idle deletion is immediate and single-shot", { try await SessionDeletionTests().idleDeletionIsImmediateAndSingleShot() }),
            ("Cleanup during confirmation cannot redirect deletion", { try await SessionDeletionTests().automaticCleanupWhileConfirmingDoesNotDeleteAnotherSession() }),
            ("Detached deletion uses the same confirmation", { try await SessionDeletionTests().detachedWindowCommandUsesTheSameConfirmation() }),
            ("Automatic cleanup reconciles both catalog/poll orders without warnings", { try await SessionLifecycleTests().cleanupOrdersNeverPublishConnectionWarnings() }),
            ("Cleanup preserves unsent drafts and genuine observation failures", { try await SessionLifecycleTests().cleanupPreservesDraftsAndRealFailures() }),
            ("Intentional child stops never flash attention during automatic cleanup", { try await ChildStopAttentionTests().intentionalStopNeverFlashesAttentionDuringChildCleanup() }),
            ("Child stops preserve genuine failures, storage warnings and approval", { try await ChildStopAttentionTests().childStopKeepsRealFailuresStorageAndApprovalActionable() }),
            ("Cleanup settles remote cancellation without hiding real errors", { try await SessionLifecycleTests().cleanupSettlesRemoteCancellationWithoutHidingRealErrors() }),
            ("Stale catalogs and observer generations cannot remove new residents", { try await SessionLifecycleTests().staleCatalogsAndObserverGenerationsCannotRemoveNewResidents() }),
            ("Creation and registration survive older catalog absence", { try await SessionLifecycleTests().creationAndRegistrationSurviveOlderAbsence() }),
            ("Automatic cleanup loads an evicted parent with a safe failure fallback", { try await SessionLifecycleTests().cleanupLoadsEvictedParentAndKeepsSafeFallback() }),
            ("Cleanup during navigation respects parent window ownership", { try await SessionLifecycleTests().cleanupDuringNavigationRespectsParentWindowOwnership() }),
            ("Native composer focus follows repeated requests, rapid navigation and cleanup", { try await SessionLifecycleTests().nativeComposerFocusFollowsRequestsAndCleanup() }),
            ("Attachment remove marks stay centered at 1× and 2×", { try AttachmentRemoveButtonTests().marksStayCentered() }),
            ("Child-session navigation preserves approvals without replaying work", { try await DelegationTests().childNavigationPreservesApprovalAndDoesNotReplayWork() }),
            ("Child steering targets the owned operation, including initial snapshot races", { try await DelegationTests().childSteeringUsesExistingOperation() }),
            ("Deletion reconciles child sessions and returns focus to retained parents", { try await DelegationTests().parentDeletionRemovesResidentChildrenWithoutWaitingForSync() }),
            ("Child content keeps its inset and full width in light and dark sidebars", { try SidebarRowAnimationTests().childContentInsetsStayInsideItsFullWidth() }),
            ("Sidebar height interpolation moves neighbors without compressing natural content", { try SidebarRowAnimationTests().interpolatedHeightAllocatesLayoutWithoutCompressingContent() }),
            ("Sub-agent changes preserve native row identity, child insets and parent alignment", { try await SessionPresentationTests().subagentsResizeTheirNativeParentRowWithoutReplacingIt() }),
            ("Delegation cards preserve tasks and failures", { try DelegationTests().delegationPresentationPreservesTaskAndFailure() }),
            ("Message image count, bytes and dense-selection dimensions", { try MessageImageLimitTests.check() }),
            ("File drops copy bytes and preserve atomic mixed imports", { try await FileAttachmentTests().copiesFilesAndKeepsMixedImportsAtomic() }),
            ("Queued files retain their operation, restore cards and never replay", { try await FileAttachmentTests().queuesFilesWithoutReplayingOrChangingOperation() }),
            ("Queued input projects attachments outside the transcript and promotes by ID", { try await QueuedInputTests().projectsQueuedAttachmentsAndPromotesByStableID() }),
            ("Queued input cancellation waits for the snapshot and is gated during Stop and sync", { try await QueuedInputTests().cancellationWaitsForSnapshotAndIsDisabledDuringStopAndSync() }),
            ("Queued input cancellation failures reconcile without replay or duplicate promoted rows", { try await QueuedInputTests().cancellationFailuresReconcileWithoutReplayOrDuplicatingPromotedInput() }),
            ("Indicator gray bases stay visible under zero, partial and full accent pulses", { try WorkingIndicatorTests().grayBasesRemainVisibleUnderAccentPulses() }),
            ("Indicator layers animate, freeze and stop when hidden or detached", { try WorkingIndicatorTests().layerAnimationLifecycle() }),
            ("System-accent user bubbles support text and images in light and dark mode", { try await TranscriptTests().userBubblesSupportTextAndImagesInBothAppearances() }),
            ("Update availability restores before checks and clears when obsolete", { try UpdateNoticeTests().availabilityRestoresBeforeCheckingAndClearsWhenObsolete() }),
            ("Update badge dismissal persists per build", { try UpdateNoticeTests().dismissalSurvivesRelaunchAndOnlyHidesThatBuild() }),
            ("Silent update checks throttle failures and respect busy sessions", { try UpdateNoticeTests().silentChecksAreThrottledAndDoNotConsumeBusyAttempts() }),
            ("Update badge fits sidebar widths in light and dark appearances", { try UpdateNoticeTests().badgeFitsSidebarWidths() }),
            ("Window placement round-trips without toolbar height drift", { try MainWindowGeometryTests().roundTripsWithoutChromeDrift() }),
            ("Window placement adapts to changed and missing displays", { try MainWindowGeometryTests().adaptsToDisplayChanges() }),
            ("Window placement ignores invalid preferences", { try MainWindowGeometryTests().rejectsInvalidPreferences() }),
            ("Shell headers keep commands in expanded details", { try ToolPresentationTests().shellHeadersPreserveCommandAndResults() }),
            ("Tool summaries describe inputs and preserve results", { try ToolPresentationTests().describesInputsAndPreservesResults() }),
            ("Tool presentation preserves failures and unknown arguments", { try ToolPresentationTests().handlesFailuresAndUnknownArgumentsHonestly() }),
            ("Image generation shows only prompt inputs with unchanged headers", { try ImageGenerationPresentationTests().showsOnlyPromptInputsWithoutChangingTheHeader() }),
            ("Only completed generated images become transcript publications", { try await ImageGenerationPresentationTests().onlyCompletedGeneratedImagesBecomeTranscriptRows() }),
            ("Screenshot listings are activity-only and captures stay in expanded tool cards", { try ImageGenerationPresentationTests().screenshotPreviewsStayInExpandedToolCards() }),
            ("Sent-message navigation traverses user rows and returns to the bottom", { try MessageNavigationTests().traversesSentMessagesAndReturnsToBottom() }),
            ("Sent-message navigation preserves targets and resumes from manual scrolling", { try MessageNavigationTests().preservesTargetDuringUpdatesAndResumesFromManualScroll() }),
            ("Sent-message navigation handles empty and independent transcripts", { try MessageNavigationTests().emptySingleAndIndependentTranscripts() }),
            ("Transcript click-away selection clearing", { try TranscriptSelectionTests().clearsOtherSelectionsWithoutStealingClicks() }),
            ("Composer keeps its height while working and stopping", { try TranscriptTests().composerKeepsItsHeightWhileWorking() }),
            ("Full-window transcript scrollbar fits split layouts and toggles", { try await TranscriptScrollerLayoutTests().nativeKnobFitsTheActualSplitWindowThroughResizesAndToggles() }),
            ("Transcript keeps the full native scrollbar knob and hit geometry", { try TranscriptScrollerTests().keepsTheFullNativeKnobAndHitGeometryAcrossStylesAndResizes() }),
            ("Composer aligns with overlay and legacy transcript scrollbars", { try await TranscriptTests().composerInsetMatchesTranscriptViewport() }),
            ("Transcript live resize commits widths before display", { try TranscriptTests().resizingCommitsRowsBeforeDisplay() }),
            ("Batched transcript measurements preserve geometry across resize and edits", { try TranscriptTests().batchedMeasurementsPreserveGeometryAcrossResizeAndEdits() }),
            ("Transcript reuses measurements without losing streaming or selection", { try await TranscriptTests().reusesMeasurementsWithoutLosingStreamingOrSelection() }),
            ("Formatted transcript resize retains hosts and measures each row once", { try await TranscriptTests().resizingFormattedRowsKeepsHostsAndMeasuresOnce() }),
            ("Near-bottom scrolling does not snap to the edge", { try TranscriptTests().preservesNearBottomScrolling() }),
            ("Virtual transcript geometry and scroll anchors", { try TranscriptTests().geometryPreservesAnchors() }),
            ("Fitted illustrations preserve native read geometry", { try TranscriptTests().fittedIllustrationsPreserveNativeReadGeometry() }),
            ("Tool run history pairs results and preserves publication rows", { try ToolRunHistoryTests().projectsHistory() }),
            ("Tool run history seeds edit card expansion on arrival", { try ToolRunHistoryTests().editCardExpansionOnArrival() }),
            ("Tool run history paints the recycled badge on first display", { try await ToolRunHistoryTests().recycledBadgeDrawsOnFirstDisplay() }),
            ("Tool run history disclosure survives recycling without scrolling", { try await ToolRunHistoryTests().expandsInPlace() }),
            ("Virtual transcript mounts only viewport rows", { try await TranscriptTests().mountsBoundedRowsAndRestoresPosition() }),
            ("Backend compaction snapshots preserve activity and status", { try AgentIntegrationTests().compactionSnapshotsPreserveActivity() }),
            ("Legacy compaction enters tool history only after it finishes", { try TranscriptTests().legacyCompactionJoinsToolHistoryOnlyWhenFinished() }),
            ("Read file headers show actual line ranges", { try ReadFileSummaryTests().showsActualReturnedLines() }),
            ("Tool file links route executable targets to the text editor at click time", { try ToolFileTargetTests().routesFileLinksAtClickTime() }),
            ("Account usage remaining allowance and expiry", { try AccountUsageLabelTests().remainingAllowanceAndExpiry() }),
            ("Remote settings cache survives reentry and stays backend-scoped", { try await RemoteAccessSettingsCacheTests().stateSurvivesReentryAndStaysBackendScoped() }),
            ("Remote switch mounts at its last confirmed position across launches", { try await RemoteAccessSettingsCacheTests().firstFrameUsesConfirmedPositionAcrossLaunches() }),
            ("Remote refresh publishes only changes and preserves relay drafts", { try await RemoteAccessSettingsCacheTests().refreshPublishesOnlyChangesAndPreservesRelayDraft() }),
            ("Remote read failures preserve cache and allow recovery", { try await RemoteAccessSettingsCacheTests().readFailuresPreserveCacheAndAllowRecovery() }),
            ("Older and cancelled remote reads cannot replace fresh state", { try await RemoteAccessSettingsCacheTests().olderAndCancelledReadsDoNotReplaceFreshState() }),
            ("Stale remote polls cannot replace toggle acknowledgements", { try await RemoteAccessSettingsCacheTests().stalePollDoesNotReplaceToggleAcknowledgement() }),
            ("Remote toggles use acknowledgements and reconcile without replay", { try await RemoteAccessSettingsCacheTests().toggleUsesAcknowledgementAndReconcilesWithoutRetry() }),
            ("Pairing QR prepares stable scan and copy content", { try RemoteAccessSettingsTests().pairingQRCodePreparesStableScanAndCopyContent() }),
            ("Image preview anchors pinch zoom and bounds two-finger panning", { try ChatImageViewportTests().anchoredZoomAndBoundedPan() }),
            ("Image preview clips the zoomed crop and resets on selection", { try ChatImageViewportTests().clippedRenderingAndSelectionReset() }),
            ("Media popup dismissal immediately releases backdrop and card hit targets", { try MediaPopupHitTestingTests().dismissalImmediatelyReleasesPane() }),
            ("Pairing popup keeps a white QR container and stable clipboard content in both appearances", { try PairingQRCodePopupTests().readableCodeAndStableCopyInBothAppearances() }),
            ("Remote settings commit once and disable with an invalid draft", { try await RemoteAccessSettingsTests().savesOnCommitAndDisablesWithInvalidDraft() }),
            ("Remote toggle failures revert without replay", { try await RemoteAccessSettingsTests().failedToggleRevertsWithoutRetry() }),
            ("Account usage fits settings widths", { try AccountUsageLabelTests().fitsAvailableWidths() }),
            ("Composer paste badges replace selections and copy as full text", { try ComposerPasteEditingTests().replacesSelectionAndCopiesMixedBadgeText() }),
            ("Composer paste badges support atomic undo and redo", { try ComposerPasteEditingTests().undoesAndRedoesAtomicPasteEdits() }),
            ("Composer paste badges start at 800 characters", { try ComposerPasteEditingTests().badgesOnlyUseLargePastes() }),
            ("Composer paste badges share the body line height", { try ComposerPasteEditingTests().badgeDoesNotGrowASingleLine() }),
            ("Composer paste badges stay compact and conversation-local", { try ComposerPasteEditingTests().restoresCompactBadgeWithoutCrossingSessions() }),
            ("Composer paste badges submit verbatim on turns and steering", { try await ComposerPasteSubmissionTests().turnsAndSteeringSubmitPastesVerbatim() }),
            ("Message paste badges render with native tooltips and copy full text", { try UserBubblePasteTests().rendersAndCopiesCompactPastes() }),
            ("Message paste badges fall back to plain text for invalid ranges", { try UserBubblePasteTests().invalidRangesKeepEntireMessagePlain() }),
            ("Composer command and path isolation", { try ComposerCommandTests().recognizesOnlyLeadingCommands() }),
            ("Composer cursor excludes controls", { try ComposerCursorTests().excludesControlsWithoutLeavingGaps() }),
            ("Transcript cursor regions respect overlay coverage without hiding text", { try ComposerCursorTests().overlappingTranscriptPointersAreRestoredWithoutMovingTheMouse() }),
            ("Composer lifecycle restores the latest ownership and state position", { try await ComposerLifecycleTests().restoresLatestPositionOnOwnershipAndStateChanges() }),
            ("Composer lifecycle pending restores cannot overwrite native input", { try await ComposerLifecycleTests().pendingRestoresCannotOverwriteNewNativeInput() }),
            ("Composer lifecycle nonowners cannot restore or publish edits", { try await ComposerLifecycleTests().nonOwnersCannotRestoreOrPublishEditingCallbacks() }),
            ("Composer lifecycle blur cancels queued and consumed focus requests", { try await ComposerLifecycleTests().blurCancelsQueuedFocusAndConsumedRequestsStayConsumed() }),
            ("Composer lifecycle disabled editors defer only unconsumed focus", { try await ComposerLifecycleTests().disabledEditorsDeferOnlyUnconsumedFocusAndIgnoreCommands() }),
            ("Composer bridges focus state and preserves marked text through updates", { try await ComposerTextInputTests().bridgesFocusAndPreservesComposition() }),
            ("Retired composers cannot apply queued focus or binding updates", { try await ComposerTextInputTests().retiredEditorsCannotApplyQueuedFocus() }),
            ("Composer preserves its viewport and selection across focus changes", { try await ComposerTextInputTests().preservesViewportAcrossFocusChanges() }),
            ("Composer renders a consistent caret at line starts and ends", { try ComposerTextInputTests().drawsConsistentCaret() }),
            ("Submitted attachments forward vertical scrolling to the transcript", { try AttachmentScrollTests().submittedAttachmentsForwardVerticalScrolling() }),
            ("Composer sizes wrapped drafts and routes editing commands", { try ComposerTextInputTests().sizesAndRoutesEditingCommands() }),
            ("New sends reserve response space without following streaming content", { try TranscriptTurnScrollTests().anchorsNewSendsWhileResponsesFillSpace() }),
            ("Sent-turn scrolling survives resize, remount and manual reading", { try TranscriptTurnScrollTests().preservesReadingAndSupportsExplicitFollowing() }),
            ("Downward scrolling to the bottom resumes transcript tracking, not streaming growth", { try TranscriptTurnScrollTests().resumesFollowingOnlyAfterScrollingDownToBottom() }),
            ("First sends anchor before the viewport is laid out", { try TranscriptTurnScrollTests().anchorsBeforeInitialLayout() }),
            ("Queued send viewport preserves reading and bottom following through promotion", { try await TranscriptTurnScrollTests().queuedPromotionPreservesReadingAndBottomFollowing() }),
            ("Streaming visual growth coalesces and stays bounded", { try TranscriptScrollTests().growthCoalescesWithoutMovingLogicalGeometry() }),
            ("Completion preserves only identical rendering and passive hit tests are inert", { try TranscriptScrollTests().completionPreservesOnlyIdenticalRendering() }),
            ("Streaming pins every measured pass and respects manual opt-out", { try TranscriptScrollTests().pinsEveryMeasuredPassAndRespectsManualOptOut() }),
            ("Bottom following survives native geometry and rubber-band rebound", { try TranscriptScrollTests().bottomFollowSurvivesNativeGeometryAndBounce() }),
            ("Elastic transcript keeps visible replies with the thinking footer", { try TranscriptScrollTests().elasticScrollKeepsVisibleRepliesWithThinkingFooter() }),
            ("A downward boundary wheel resumes a short reserved turn", { try TranscriptScrollTests().boundaryWheelResumesShortReservedTurn() }),
            ("Header underlap preserves transcript geometry and anchors", { try TranscriptScrollTests().headerUnderlapPreservesGeometryAndAnchors() }),
            ("Transcript scroll routing and gesture isolation", { try TranscriptScrollTests().routesVerticalGesturesWithoutStealingOtherScrolling() }),
            ("Empty tool steps do not move the transcript", { try TranscriptTests().emptyToolStepsDoNotMoveTranscript() }),
            ("Rendered edits preserve selection and code append positions", { try LinkedTextTests().renderedEditsPreserveSelectionAndCodeAppendPositions() }),
            ("Linked text wrapping, resizing and updates", { try LinkedTextTests().measuresWrappingAcrossWidthsAndUpdates() }),
            ("Streaming Markdown stabilizes unfinished tails and finishes canonically", { try StreamingMarkdownTests().projectsOnlyUnfinishedTails() }),
            ("Markdown native code and table surfaces have whole-block rounded corners", { try MarkdownBlockBackgroundTests().roundsNativeCodeAndTableSurfaces() }),
            ("Markdown selection across blocks and streaming updates", { try MarkdownSelectionTests().selectsAndCopiesAcrossBlocksWithoutLosingFormatting() }),
            ("Markdown blocks and streaming code", { try MarkdownTests().preservesBlocksAndStreamingCode() }),
            ("Markdown link and image safety", { try MarkdownTests().stripsActiveContentAndUnsafeLinks() }),
            ("Image gallery stays in its source and keeps transcript order", { try MarkdownImageTests().galleryStaysInItsSourceAndUsesTranscriptOrder() }),
            ("Image gallery loads only the selected direct image", { try await MarkdownImageTests().galleryOnlyLoadsTheDirectImageItSelects() }),
            ("Markdown online images show the native spinner only for slow loads", { try await MarkdownImageTests().onlinePlaceholdersShowNativeSpinnerOnlyForSlowLoads() }),
            ("Markdown images load on visible draw and size to decoded widths", { try await MarkdownImageTests().directImagesLoadOnVisibleDrawAndUseDecodedWidths() }),
            ("Markdown image cancellation stops in-flight and queued draws", { try await MarkdownImageTests().directImagesCancelInFlightAndDropQueuedDraws() }),
            ("Markdown image rows reflow without changing selection or moving when pixels arrive", { try await MarkdownImageTests().nativeRowsReflowImagesWithoutSplittingText() }),
            ("Markdown image loading is snapshot-scoped and imported cards stay ordinary", { try await MarkdownImageTests().imagesLoadOnlyFromSnapshotAndImportsStayOrdinary() }),
            ("Compact edit diff line numbers and inline highlights", { try DiffTests().compactGutterAndInlineChanges() }),
            ("Selected and unselected sidebar roots vend native drag payloads", { try await SidebarNativeReorderTests().selectedAndUnselectedRootsVendDragPayloads() }),
            ("Sidebar drops publish immediately and reconcile persistence without retry", { try await SessionPresentationTests().reorderPublishesBeforePersistenceAndReconciles() }),
            ("Workspace picker and creation preserve the current conversation until success", { try await SidebarCreationTests().pickerKeepsCurrentUntilCreationCompletes() }),
            ("New session rows and selection arrive together at the top", { try await SessionPresentationTests().newSessionStartsAtTop() }),
            ("Session creation failures preserve selection and navigation wins", { try await SessionPresentationTests().creationKeepsCurrentOnFailureAndDoesNotStealNavigation() }),
            ("Deletion cancels sync reads and resumes after failure", { try await SessionPresentationTests().deletionIgnoresStreamClosureAndResumesOnFailure() }),
            ("Unsubmitted drafts survive navigation and uncertain creation", { try await BackendFollowupTests().localDraftSurvivesNavigationAndUncertainCreate() }),
            ("Remote deletion reconciles without losing local drafts", { try await BackendFollowupTests().remoteDeletionReconcilesAndPreservesLocalDraft() }),
            ("New sessions use Settings defaults and request a workspace", { try await BackendFollowupTests().freshSessionsUseSettingsDefaultsAndRequestWorkspace() }),
            ("Model catalogs survive launch and reconcile successful refreshes", { try await BackendFollowupTests().modelCatalogSurvivesLaunchAndRefreshes() }),
            ("Account usage refreshes only on opening settings", { try await BackendFollowupTests().usageRefreshesOnlyOnSettingsRequest() }),
            ("Mid-turn commands apply once after idle", { try await BackendFollowupTests().commandsWaitForIdleAndPreserveApprovals() }),
            ("Compaction capabilities are conservative and model-specific", { try await CompactionCapabilityTests().reportedCapabilityIsConservativeAndModelSpecific() }),
            ("Compaction capability respects pending input and empty history", { try await CompactionCapabilityTests().busyRequestsRemainQueueableButPendingAndEmptyHistoryAreUnavailable() }),
            ("Queued compaction rechecks capabilities after model selection", { try await CompactionCapabilityTests().queuedCompactionRechecksCapabilityAfterModelSelection() }),
            ("Compaction queues and uncertain settings stop queued effects", { try await BackendFollowupTests().compactQueuesOnceAndConfigurationFailureStopsActions() }),
            ("Pending and running compaction queue sends once without consuming new drafts", { try await CompactionQueueTests().pendingAndRunningCompactionQueueOnceWithoutConsumingNewDrafts() }),
            ("Uncertain compaction and queue requests never start a fallback turn", { try await CompactionQueueTests().uncertainCompactionOrQueueNeverFallsBackToANewTurn() }),
            ("Stop before compaction acceptance retains drafts and operation ownership", { try await CompactionQueueTests().stopBeforeCompactionReceiptRetainsDraftAndTargetsAcceptedOperation() }),
            ("Compaction sends preserve configuration ordering and uncertain-write safety", { try await CompactionQueueTests().compactionDoesNotBypassConfigurationSavesOrUncertainWrites() }),
            ("Desktop binds remote chats before capture without prompting", { try await RemoteDesktopTests().remoteBindingEnablesCaptureOnUseAndClearsOnDisconnect() }),
            ("Desktop rejects invalid remote bindings without capture", { try await RemoteDesktopTests().invalidRemoteBindingsFailClosedWithoutCapture() }),
            ("Desktop requests OS access on use and never shares late captures", { try await BackendFollowupTests().desktopRequestsOSPermissionOnUseAndDiscardsCancelledCapture() }),
            ("Desktop replies preserve correlation without retry", { try await BackendFollowupTests().desktopRepliesExactlyOnceWithoutRetry() }),
            ("Notifications share one idle stream and filter revisions", { try await ChangeNotificationTests().sharedIdleAndRevisionSpecificCatchup() }),
            ("Notifications subscribe before reads and retain concurrent invalidations", { try await ChangeNotificationTests().subscribeBeforeReadAndChangesDuringRead() }),
            ("Notifications reconnect with catchup and bounded backoff", { try await ChangeNotificationTests().reconnectCatchupAndBoundedBackoff() }),
            ("Only explicit unsupported notifications enable legacy polling", { try await ChangeNotificationTests().explicitUnsupportedOnlyAndLegacyCadence() }),
            ("Catalog notifications preserve read races and legacy fallback", { try await ChangeNotificationTests().catalogFallbackAndReadRace() }),
            ("Superseded catalog reads retain their invalidation", { try await ChangeNotificationTests().supersededCatalogReadRetainsInvalidation() }),
            ("Transcript read failures recover without catalog changes", { try await ChangeNotificationTests().transientReadFailuresRecoverWithoutCatalogChanges() }),
            ("Notifications coalesce, handle epoch/removal and close independently", { try await ChangeNotificationTests().coalescesEpochRemovalAndShutdown() }),
            ("Warm switching keeps hidden notification readers current", { try await ChangeNotificationTests().warmSwitchingKeepsHiddenResidentsCurrent() }),
            ("Native projection reuse preserves exact rows and investigation bindings", { try await AgentProjectionReuseTests().verifiedTailPreservesExactRowsAndInvestigationBindings() }),
            ("Native projection reuse rejects skipped, direct, malformed and unproved bases", { try AgentProjectionReuseTests().refusesSkippedDirectMalformedAndUnprovedBases() }),
            ("Native projection reuse rebuilds queue, active and changed shapes", { try AgentProjectionReuseTests().queueActiveAndShapeChangesReconstruct() }),
            ("Native projection reuse preserves image hydration and latest text", { try await AgentProjectionReuseTests().hydrationUsesLatestTextAndReferences() }),
            ("Native projection reuse rejects out-of-order suffix responses", { try await AgentProjectionReuseTests().lateSuffixCannotOverwriteANewerUnchangedRead() }),
            ("Native projection reuse ignores superseded restore", { try await AgentProjectionReuseTests().supersededRestoreCannotInstallItsProjection() }),
            ("Typed sync preserves cursor proof without history encoding", { try AgentTranscriptSyncTests().typedStatePreservesProofAndRejectsInvalidPages() }),
            ("Mac transcript sync pages large history and merges only its suffix", { try await AgentTranscriptSyncTests().pagesHistoryAndMergesOnlyTheChangedSuffix() }),
            ("Mac transcript sync backfills tool calls before publishing results", { try await AgentTranscriptSyncTests().backfillsToolCallsBeforePublishingResults() }),
            ("Mac transcript sync resets changed history and rejects wrong sessions", { try await AgentTranscriptSyncTests().resetsChangedHistoryAndRejectsWrongConversations() }),
            ("Agent incremental Unicode updates reconcile by stable identity", { try await AgentEventTests().streamsAndReconcilesWithoutReplacingRenderer() }),
            ("Agent sync recovers one failed read without replaying work", { try await AgentEventTests().reconnectsObserverOnceWithoutReplayingWork() }),
            ("Cancellation keeps ownership through cleanup", { try await AgentEventTests().cancellationOwnsCleanupAndUsesExactID() }),
            ("Stop and close during image/file uploads retain drafts without dispatch", { try await SubmissionSafetyTests().stopAndCloseDuringUploadsNeverDispatchAndPreserveDrafts() }),
            ("Stop after dispatch reconciles once and cancels only the confirmed operation", { try await SubmissionSafetyTests().stopAfterDispatchReconcilesOnceAndCancelsOnlyConfirmedOperation() }),
            ("Uncertain configuration never retries", { try await AgentEventTests().configurationFailureDoesNotRetry() }),
            ("Agent snapshot reconciliation and approvals", { try await AgentIntegrationTests().snapshotAndApproval() }),
            ("Tool batch cards keep order and identity from approval to result", { try AgentIntegrationTests().toolBatchOrder() }),
            ("Failed approval decisions reconcile pending state without replay", { try await ToolApprovalRecoveryTests().failedDecisionsReconcileAuthoritativelyWithoutResending() }),
            ("Live Auto keeps the composer label until the authoritative read in both directions", { try await LiveAutoModeTests().activeModeChangesWaitForSnapshotBeforeUpdatingComposerLabel() }),
            ("Live Auto preserves the pending approval", { try await LiveAutoModeTests().modeChangePreservesPendingApproval() }),
            ("Live Auto reconciles failed writes without retry", { try await LiveAutoModeTests().failedModeWritesReconcileWithoutRetry() }),
            ("Queued images retain their operation and never replay", { try await ImageQueueTests().queuesImagesWithoutReplayingOrChangingOperation() }),
            ("Uncertain submissions never retry", { try await AgentIntegrationTests().uncertainSendIsNotRetried() }),
            ("Live image transport and renderer size boundary", { try await HTTPConsumerTests().liveImageResponseBoundary() }),
            ("HTTP redirects and interrupted mutations never replay", { try await HTTPConsumerTests().redirectsAndInterruptedMutationsAreNotReplayed() }),
            ("HTTPS rejects an untrusted certificate without fallback", { try await HTTPConsumerTests().tlsRejectsUntrustedCertificate() }),
            ("Bundle configuration preserves defaults and accepts isolated overrides", { try AgentBundleConfigurationTests().defaultsAndOverrides() }),
            ("Bundle configuration rejects malformed profile names", { try AgentBundleConfigurationTests().rejectsInvalidProfiles() }),
            ("Bundle configuration rejects invalid or noninteger ports", { try AgentBundleConfigurationTests().rejectsInvalidPorts() }),
            ("Bundle configuration isolates saved checks and fails closed", { try AgentBundleConfigurationTests().savedChecksStayIsolatedAndFailClosed() }),
            ("Bundled backend ignores external settings and provisions private credentials", { try AgentIntegrationTests().httpConfiguration() }),
            ("Agent transport connects to isolated Rust service", { try await AgentIntegrationTests().realService() })
        ]
        let selectedChecks = (CommandLine.arguments.contains("--quit-lifecycle") ? quitChecks : allChecks + quitChecks)
            .filter { matchesFilter($0.0) }
        for (name, check) in selectedChecks {
            do { try await check() }
            catch {
                FileHandle.standardError.write(Data("FAIL \(name): \(error)\n".utf8))
                exit(1)
            }
            print("PASS \(name)")
        }
        print("\(selectedChecks.count) checks passed.")
    }
}
