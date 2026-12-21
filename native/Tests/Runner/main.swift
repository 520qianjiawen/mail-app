import AppKit
import Foundation

MainActor.assumeIsolated {
    if CommandLine.arguments.contains("--self-test") || CommandLine.arguments.count == 1 {
        runSelfTests()
    } else if CommandLine.arguments.contains("--atlas-test") {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        Task { @MainActor in
            var checks = 0, failures = 0
            func atlasCheck(_ passed: Bool, _ label: String) {
                checks += 1
                if !passed { failures += 1; print("FAIL [Atlas]: \(label)") }
            }
            await runAtlasTests(atlasCheck)
            runAtlasReplyCountTests(atlasCheck)
            do { try await runAtlasCompanyAITests(atlasCheck) } catch { atlasCheck(false, "company analysis checks threw") }
            do { try runAtlasAIReplyTests(atlasCheck) } catch { atlasCheck(false, "AI reply checks threw") }
            await runAtlasAIReplyEditorTest(atlasCheck)
            runAtlasSignatureTests(atlasCheck)
            runAtlasImportTests(atlasCheck)
            runAtlasContactMetadataTests(atlasCheck)
            do { try runAtlasHistoryTests(atlasCheck) } catch { atlasCheck(false, "historical intake threw") }
            await runAtlasQuoteDeliveryTests(atlasCheck)
            await runAtlasSettingsTests(atlasCheck)
            await runAtlasDashboardRenderTests(atlasCheck)
            print("\(failures == 0 ? "PASS" : "FAIL"): \(checks) isolated Atlas checks (\(failures) failures).")
            fflush(stdout); exit(failures == 0 ? 0 : 1)
        }
        app.run()
    } else if CommandLine.arguments.contains("--smtp-test") {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        Task { @MainActor in
            var checks = 0, failures = 0
            await runMailSMTPOutcomeTests { passed, label in
                checks += 1
                if !passed { failures += 1; print("FAIL [smtp]: \(label)") }
            }
            print("\(failures == 0 ? "PASS" : "FAIL"): \(checks) isolated SMTP outcome checks (\(failures) failures).")
            fflush(stdout); exit(failures == 0 ? 0 : 1)
        }
        app.run()
    } else if CommandLine.arguments.contains("--send-repair-test") {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        DispatchQueue.main.asyncAfter(deadline: .now() + 120) { print("FAIL: send repair checks timed out"); fflush(stdout); exit(1) }
        Task { @MainActor in
            var checks = 0, failures = 0
            await runMailSendRepairTests { condition, label in
                checks += 1
                if !condition { failures += 1; print("FAIL [send-repair]: \(label)") }
            }
            print("\(failures == 0 ? "PASS" : "FAIL"): \(checks) isolated send repair checks (\(failures) failures).")
            fflush(stdout); exit(failures == 0 ? 0 : 1)
        }
        app.run()
    } else if CommandLine.arguments.contains("--workflow-repair-test") {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        DispatchQueue.main.asyncAfter(deadline: .now() + 90) { print("FAIL: workflow repair checks timed out"); fflush(stdout); exit(1) }
        Task { @MainActor in
            var checks = 0, failures = 0
            await runMailWorkflowRepairTests { condition, label in
                checks += 1
                if !condition { failures += 1; print("FAIL [workflow-repair]: \(label)") }
            }
            print("\(failures == 0 ? "PASS" : "FAIL"): \(checks) isolated workflow repair checks (\(failures) failures).")
            fflush(stdout); exit(failures == 0 ? 0 : 1)
        }
        app.run()
    } else if CommandLine.arguments.contains("--sync-test") {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) {
            print("FAIL: mailbox synchronization regression suite exceeded 30 seconds")
            fflush(stdout); exit(1)
        }
        Task { @MainActor in
            var checks = 0, failures = 0
            await runMailSyncReconciliationTests { passed, label in
                checks += 1
                if !passed { failures += 1; print("FAIL [mail-sync]: \(label)") }
            }
            await runMailViewSyncTests { passed, label in
                checks += 1
                if !passed { failures += 1; print("FAIL [mail-view-sync]: \(label)") }
            }
            await runMailConversationReadTests { passed, label in
                checks += 1
                if !passed { failures += 1; print("FAIL [conversation-read]: \(label)") }
            }
            await runMailMutationOrderTests { passed, label in
                checks += 1
                if !passed { failures += 1; print("FAIL [mutation-order]: \(label)") }
            }
            await runMailReadingLifecycleTests { passed, label in
                checks += 1
                if !passed { failures += 1; print("FAIL [reading-lifecycle]: \(label)") }
            }
            print("\(failures == 0 ? "PASS" : "FAIL"): \(checks) isolated mailbox synchronization checks (\(failures) failures).")
            fflush(stdout); exit(failures == 0 ? 0 : 1)
        }
        app.run()
    } else {
        runSelfTests()
    }
}
