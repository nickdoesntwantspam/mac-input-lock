import Foundation
import Observation
import Sparkle

@MainActor
@Observable
final class AppUpdater: NSObject, SPUUpdaterDelegate {
    @ObservationIgnored private let stateProvider: () -> AppModel.State
    @ObservationIgnored private let deferralCoordinator = UpdateDeferralCoordinator()
    @ObservationIgnored private var updaterController: SPUStandardUpdaterController?
    @ObservationIgnored private var canCheckObservation: NSKeyValueObservation?

    private(set) var updaterCanCheck = false

    init(stateProvider: @escaping () -> AppModel.State) {
        self.stateProvider = stateProvider
        super.init()
        let controller = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: self,
            userDriverDelegate: nil
        )
        updaterController = controller
        updaterCanCheck = controller.updater.canCheckForUpdates
        canCheckObservation = controller.updater.observe(
            \.canCheckForUpdates,
            options: [.initial, .new]
        ) { [weak self] _, change in
            guard let canCheck = change.newValue else { return }
            Task { @MainActor in
                self?.updaterCanCheck = canCheck
            }
        }
    }

    func canCheckForUpdates(while state: AppModel.State) -> Bool {
        UpdateSafetyPolicy.allowsUpdateWork(while: state) && updaterCanCheck
    }

    func checkForUpdates() {
        guard UpdateSafetyPolicy.allowsUpdateWork(while: stateProvider()) else {
            return
        }
        updaterController?.checkForUpdates(nil)
    }

    func applyAutomaticUpdatePreferences(checksEnabled: Bool, downloadsEnabled: Bool) {
        guard let updater = updaterController?.updater else { return }
        updater.automaticallyChecksForUpdates = checksEnabled
        updater.automaticallyDownloadsUpdates = checksEnabled && downloadsEnabled
    }

    func stateDidChange(to state: AppModel.State) {
        deferralCoordinator.stateDidChange(to: state) { [weak self] in
            self?.updaterController?.updater.resetUpdateCycleAfterShortDelay()
        }
    }

    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        guard UpdateSafetyPolicy.allowsUpdateWork(while: stateProvider()) else {
            deferralCoordinator.recordBlockedCheck()
            throw NSError(
                domain: "com.nicholaswilliams.MacInputLock.Updates",
                code: 1,
                userInfo: [
                    NSLocalizedDescriptionKey: "Mac Input Lock will check for updates after input is restored."
                ]
            )
        }
    }

    func updater(
        _ updater: SPUUpdater,
        shouldPostponeRelaunchForUpdate item: SUAppcastItem,
        untilInvokingBlock installHandler: @escaping () -> Void
    ) -> Bool {
        deferralCoordinator.postponeInstallation(
            while: stateProvider(),
            installHandler: installHandler
        )
    }
}
