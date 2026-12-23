//
//  SettingsManager.swift
//  Loop
//
//  Created by Pete Schwamb on 2/27/22.
//  Copyright © 2022 LoopKit Authors. All rights reserved.
//

import Foundation
import LoopKit
import UserNotifications
import UIKit
import Combine
import LoopCore
import LoopKitUI
import os.log


@MainActor
protocol DeviceStatusProvider {
    var pumpManagerStatus: PumpManagerStatus? { get }
    var cgmManagerStatus: CGMManagerStatus? { get }
    var pumpSupportedBasalRates: [Double]? { get }
    var pumpMaximumBasalScheduleEntryCount: Int? { get }
}

@MainActor
@Observable
class SettingsManager {

    let settingsStore: SettingsStore?

    var remoteDataServicesManager: RemoteDataServicesManager?

    var analyticsServicesManager: AnalyticsServicesManager?

    /// Settings are stored once this is set, so a stored snapshot knows the pump.
    var deviceStatusProvider: DeviceStatusProvider? {
        didSet {
            storeSettings()
        }
    }

    var alertMuter: AlertMuter

    var displayGlucosePreference: DisplayGlucosePreference?

    private var storedSettings: StoredSettings

    private var remoteNotificationRegistrationResult: Swift.Result<Data,Error>?

    private var isStoreWaitingForDevices = false

    /// True once every profile file is handled; the files change only while another build runs.
    @ObservationIgnored private var fileTherapyProfilesSettled = false

    /// True while the profiles of earlier stored settings are restored.
    @ObservationIgnored private var isRestoringTherapyProfiles = false

    /// The fingerprints of the profile files imported since launch, by file name, until settings stored after `date` hold them.
    @ObservationIgnored private var fileTherapyProfilesImported: (date: Date, fingerprints: [String: String])?

    private var cancellables: Set<AnyCancellable> = []

    private let log = OSLog(category: "SettingsManager")

    var dosingEnabled: Bool {
        get { storedSettings.dosingEnabled }
        set { storedSettings.dosingEnabled = newValue }
    }

    init(cacheStore: PersistenceController?, expireAfter: TimeInterval, alertMuter: AlertMuter, analyticsServicesManager: AnalyticsServicesManager? = nil)
    {
        self.analyticsServicesManager = analyticsServicesManager

        self.alertMuter = alertMuter

        if let cacheStore {
            settingsStore = SettingsStore(store: cacheStore, expireAfter: expireAfter)
        } else {
            settingsStore = nil
        }

        if let latest = settingsStore?.latestSettings {
            storedSettings = latest
        } else {
            log.default("SettingsStore has no settings: initializing empty StoredSettings.")
            storedSettings = StoredSettings(automaticDosingStrategy: .automaticBolus)
        }
        Self.noteIfStoredWithoutTherapyProfiles(settingsStore?.latestSettings)

        dosingEnabled = settings.dosingEnabled

        settingsStore?.delegate = self


        // Migrate old settings from UserDefaults
        if var legacyLoopSettings = UserDefaults.appGroup?.legacyLoopSettings {
            log.default("Migrating settings from UserDefaults")
            legacyLoopSettings.insulinSensitivitySchedule = UserDefaults.appGroup?.legacyInsulinSensitivitySchedule
            legacyLoopSettings.basalRateSchedule = UserDefaults.appGroup?.legacyBasalRateSchedule
            legacyLoopSettings.carbRatioSchedule = UserDefaults.appGroup?.legacyCarbRatioSchedule
            legacyLoopSettings.defaultRapidActingModel = .rapidActingAdult

            storeSettings(newLoopSettings: legacyLoopSettings)

            UserDefaults.appGroup?.removeLegacyLoopSettings()
        }

        self.alertMuter.$configuration
            .sink { [weak self] alertMuterConfiguration in
                guard var notificationSettings = self?.settings.notificationSettings else { return }
                let newTemporaryMuteAlertsSetting = NotificationSettings.TemporaryMuteAlertSetting(enabled: alertMuterConfiguration.shouldMute, duration: alertMuterConfiguration.duration)
                if notificationSettings.temporaryMuteAlertsSetting != newTemporaryMuteAlertsSetting {
                    notificationSettings.temporaryMuteAlertsSetting = newTemporaryMuteAlertsSetting
                    self?.storeSettings(notificationSettings: notificationSettings)
                }
            }
            .store(in: &cancellables)
    }

    var loopSettings: LoopSettings {
        get {
            return LoopSettings(
                dosingEnabled: settings.dosingEnabled,
                glucoseTargetRangeSchedule: settings.glucoseTargetRangeSchedule,
                insulinSensitivitySchedule: settings.insulinSensitivitySchedule,
                basalRateSchedule: settings.basalRateSchedule,
                carbRatioSchedule: settings.carbRatioSchedule,
                preMealTargetRange: settings.preMealTargetRange,
                overridePresets: settings.overridePresets,
                maximumBasalRatePerHour: settings.maximumBasalRatePerHour,
                maximumBolus: settings.maximumBolus,
                suspendThreshold: settings.suspendThreshold,
                automaticDosingStrategy: settings.automaticDosingStrategy,
                defaultRapidActingModel: settings.defaultRapidActingModel?.presetForRapidActingInsulin,
                therapyProfiles: settings.therapyProfiles,
                activeProfileName: settings.activeProfileName,
                scheduledSwitches: settings.scheduledSwitches,
                scheduledSwitchesSettledAt: settings.scheduledSwitchesSettledAt,
                activeProfileSwitchTrigger: settings.activeProfileSwitchTrigger,
                activeProfileSwitchRequest: settings.activeProfileSwitchRequest)
        }
    }

    private func mergeSettings(newLoopSettings: LoopSettings? = nil, notificationSettings: NotificationSettings? = nil, deviceToken: String? = nil) -> StoredSettings
    {
        var newLoopSettings = newLoopSettings ?? loopSettings
        if let unknownName = newLoopSettings.synchronizeTherapyProfiles() {
            log.error("Active profile %{public}@ was not stored; it is stored again with the live settings", unknownName)
        }
        let newNotificationSettings = notificationSettings ?? settingsStore?.latestSettings?.notificationSettings

        return StoredSettings(date: Date(),
                              dosingEnabled: newLoopSettings.dosingEnabled,
                              glucoseTargetRangeSchedule: newLoopSettings.glucoseTargetRangeSchedule,
                              preMealTargetRange: newLoopSettings.preMealTargetRange,
                              overridePresets: newLoopSettings.overridePresets,
                              maximumBasalRatePerHour: newLoopSettings.maximumBasalRatePerHour,
                              maximumBolus: newLoopSettings.maximumBolus,
                              suspendThreshold: newLoopSettings.suspendThreshold,
                              deviceToken: deviceToken,
                              insulinType: deviceStatusProvider?.pumpManagerStatus?.insulinType,
                              defaultRapidActingModel: newLoopSettings.defaultRapidActingModel.map(StoredInsulinModel.init),
                              basalRateSchedule: newLoopSettings.basalRateSchedule,
                              insulinSensitivitySchedule: newLoopSettings.insulinSensitivitySchedule,
                              carbRatioSchedule: newLoopSettings.carbRatioSchedule,
                              notificationSettings: newNotificationSettings,
                              controllerDevice: UIDevice.current.controllerDevice,
                              cgmDevice: deviceStatusProvider?.cgmManagerStatus?.device,
                              pumpDevice: deviceStatusProvider?.pumpManagerStatus?.device,
                              bloodGlucoseUnit: displayGlucosePreference?.unit,
                              automaticDosingStrategy: newLoopSettings.automaticDosingStrategy,
                              pumpSupportedBasalRates: deviceStatusProvider?.pumpSupportedBasalRates,
                              pumpMaximumBasalScheduleEntryCount: deviceStatusProvider?.pumpMaximumBasalScheduleEntryCount,
                              therapyProfiles: newLoopSettings.therapyProfiles,
                              activeProfileName: newLoopSettings.activeProfileName,
                              scheduledSwitches: newLoopSettings.scheduledSwitches,
                              scheduledSwitchesSettledAt: newLoopSettings.scheduledSwitchesSettledAt,
                              activeProfileSwitchTrigger: newLoopSettings.activeProfileSwitchTrigger,
                              activeProfileSwitchRequest: newLoopSettings.activeProfileSwitchRequest)
    }

    func storeSettings(newLoopSettings: LoopSettings? = nil, notificationSettings: NotificationSettings? = nil) {

        var deviceTokenStr: String?

        if case .success(let deviceToken) = remoteNotificationRegistrationResult {
            deviceTokenStr = deviceToken.hexadecimalString
        }

        let mergedSettings = mergeSettings(newLoopSettings: newLoopSettings, notificationSettings: notificationSettings, deviceToken: deviceTokenStr)

        guard settings != mergedSettings || isStoreWaitingForDevices else {
            // Skipping unchanged settings store
            return
        }

        storedSettings = mergedSettings

        if remoteNotificationRegistrationResult == nil && FeatureFlags.remoteCommandsEnabled {
            // remote notification registration not finished
            return
        }

        guard deviceStatusProvider != nil else {
            isStoreWaitingForDevices = true
            return
        }
        isStoreWaitingForDevices = false

        if settings.insulinSensitivitySchedule == nil {
            log.default("Saving settings with no ISF schedule.")
        }

        let stored = settings
        settingsStore?.storeSettings(stored) { error in
            if let error = error {
                self.log.error("Error storing settings: %{public}@", error.localizedDescription)
            } else {
                SettingsManager.noteStoredWithTherapyProfiles(stored)
            }
        }
    }

    /// Sets a new time zone for a the schedule-based settings
    ///
    /// - Parameter timeZone: The time zone
    func setScheduleTimeZone(_ timeZone: TimeZone) {
        let shouldUpdate = settings.basalRateSchedule?.timeZone != timeZone ||
        settings.carbRatioSchedule?.timeZone != timeZone ||
        settings.insulinSensitivitySchedule?.timeZone != timeZone ||
        settings.glucoseTargetRangeSchedule?.timeZone != timeZone
        guard shouldUpdate else { return }

        self.mutateLoopSettings { settings in
            settings.basalRateSchedule?.timeZone = timeZone
            settings.carbRatioSchedule?.timeZone = timeZone
            settings.insulinSensitivitySchedule?.timeZone = timeZone
            settings.glucoseTargetRangeSchedule?.timeZone = timeZone
            settings.therapyProfiles = settings.therapyProfiles.map { $0.withTimeZone(timeZone) }
        }
    }

    private func notify(forChange context: LoopUpdateContext) {
        NotificationCenter.default.post(name: .LoopDataUpdated,
            object: self,
            userInfo: [
                LoopDataManager.LoopUpdateContextKey: context.rawValue
            ]
        )
    }

    func mutateLoopSettings(_ changes: (_ settings: inout LoopSettings) -> Void) {
        let oldValue = loopSettings
        var newValue = oldValue
        changes(&newValue)

        guard oldValue != newValue else {
            return
        }

        storeSettings(newLoopSettings: newValue)

        if newValue.insulinSensitivitySchedule != oldValue.insulinSensitivitySchedule {
            analyticsServicesManager?.didChangeInsulinSensitivitySchedule()
        }

        if newValue.basalRateSchedule != oldValue.basalRateSchedule {
            if let newValue = newValue.basalRateSchedule, let oldValue = oldValue.basalRateSchedule, newValue.items != oldValue.items {
                analyticsServicesManager?.didChangeBasalRateSchedule()
            }
        }

        if newValue.carbRatioSchedule != oldValue.carbRatioSchedule {
            analyticsServicesManager?.didChangeCarbRatioSchedule()
        }

        if newValue.defaultRapidActingModel != oldValue.defaultRapidActingModel {
            analyticsServicesManager?.didChangeInsulinModel()
        }

        analyticsServicesManager?.didChangeLoopSettings(from: oldValue, to: newValue)

        if newValue.dosingEnabled != oldValue.dosingEnabled {
            self.dosingEnabled = newValue.dosingEnabled
        }
        notify(forChange: .preferences)
    }

    func storeSettingsCheckingNotificationPermissions() {
        UNUserNotificationCenter.current().getNotificationSettings() { notificationSettings in
            DispatchQueue.main.async {
                guard let settings = self.settingsStore?.latestSettings else {
                    return
                }

                let temporaryMuteAlertSetting = NotificationSettings.TemporaryMuteAlertSetting(enabled: self.alertMuter.configuration.shouldMute, duration: self.alertMuter.configuration.duration)
                let notificationSettings = NotificationSettings(notificationSettings, temporaryMuteAlertsSetting: temporaryMuteAlertSetting)

                if notificationSettings != settings.notificationSettings
                {
                    self.storeSettings(notificationSettings: notificationSettings)
                }
            }
        }
    }

    func didBecomeActive () {
        storeSettingsCheckingNotificationPermissions()
    }

    func remoteNotificationRegistrationDidFinish(_ result: Swift.Result<Data,Error>) {
        self.remoteNotificationRegistrationResult = result
        storeSettings()
    }

    func purgeHistoricalSettingsObjects(completion: @escaping (Error?) -> Void) {
        settingsStore?.purgeHistoricalSettingsObjects(completion: completion)
    }

    // MARK: Historical queries

    func getBasalHistory(startDate: Date, endDate: Date) async throws -> [AbsoluteScheduleValue<Double>] {
        try await settingsStore?.getBasalHistory(startDate: startDate, endDate: endDate) ?? []
    }

    func getCarbRatioHistory(startDate: Date, endDate: Date) async throws -> [AbsoluteScheduleValue<Double>] {
        try await settingsStore!.getCarbRatioHistory(startDate: startDate, endDate: endDate)
    }

    func getInsulinSensitivityHistory(startDate: Date, endDate: Date) async throws -> [AbsoluteScheduleValue<LoopQuantity>] {
        try await settingsStore!.getInsulinSensitivityHistory(startDate: startDate, endDate: endDate)
    }

    func getTargetRangeHistory(startDate: Date, endDate: Date) async throws -> [AbsoluteScheduleValue<ClosedRange<LoopQuantity>>] {
        try await settingsStore!.getTargetRangeHistory(startDate: startDate, endDate: endDate)
    }

    func getDosingLimits(at date: Date) async throws -> DosingLimits {
        try await settingsStore!.getDosingLimits(at: date)
    }

}

extension SettingsManager {
    public var therapySettings: TherapySettings {
        get {
            let settings = self.settings
            return TherapySettings(
                glucoseTargetRangeSchedule: settings.glucoseTargetRangeSchedule,
                correctionRangeOverrides: CorrectionRangeOverrides(
                    preMeal: settings.preMealTargetRange
                ),
                overridePresets: settings.overridePresets,
                maximumBasalRatePerHour: settings.maximumBasalRatePerHour,
                maximumBolus: settings.maximumBolus,
                suspendThreshold: settings.suspendThreshold,
                insulinSensitivitySchedule: settings.insulinSensitivitySchedule,
                carbRatioSchedule: settings.carbRatioSchedule,
                basalRateSchedule: settings.basalRateSchedule,
                defaultRapidActingModel: settings.defaultRapidActingModel?.presetForRapidActingInsulin,
                therapyProfiles: settings.resolvedTherapyProfiles,
                activeProfileName: settings.activeProfileName,
                scheduledSwitches: settings.scheduledSwitches
            )
        }

        set {
            mutateLoopSettings { settings in
                settings.defaultRapidActingModel = newValue.defaultRapidActingModel
                settings.insulinSensitivitySchedule = newValue.insulinSensitivitySchedule
                settings.carbRatioSchedule = newValue.carbRatioSchedule
                settings.basalRateSchedule = newValue.basalRateSchedule
                settings.glucoseTargetRangeSchedule = newValue.glucoseTargetRangeSchedule
                settings.preMealTargetRange = newValue.correctionRangeOverrides?.preMeal
                settings.suspendThreshold = newValue.suspendThreshold
                settings.maximumBolus = newValue.maximumBolus
                settings.maximumBasalRatePerHour = newValue.maximumBasalRatePerHour
                settings.overridePresets = newValue.overridePresets ?? []
                if let therapyProfiles = newValue.therapyProfiles {
                    settings.therapyProfiles = therapyProfiles
                    if newValue.activeProfileName != settings.activeProfileName {
                        settings.activeProfileName = newValue.activeProfileName
                        settings.activeProfileSwitchTrigger = nil
                        settings.activeProfileSwitchRequest = nil
                    }
                }
                // Only starts after the list is set run.
                if let scheduledSwitches = newValue.scheduledSwitches, scheduledSwitches != settings.scheduledSwitches {
                    settings.scheduledSwitches = scheduledSwitches
                    settings.scheduledSwitchesSettledAt = Date()
                }
            }
        }
    }

    public func correctionRangeGuardrailForPreset(_ preset: SelectablePreset) -> Guardrail<LoopQuantity> {
        switch preset {
        case .preMeal:
            return preMealGuardrail
        default:
            return Guardrail.temporaryPresetCorrectionRange
        }
    }

    public var preMealGuardrail: Guardrail<LoopQuantity> {
        if let scheduleRange = settings.glucoseTargetRangeSchedule?.scheduleRange() {
            return Guardrail.correctionRangeOverride(
                for: .preMeal,
                correctionRangeScheduleRange: scheduleRange,
                suspendThreshold: settings.suspendThreshold
            )
        } else {
            return Guardrail.correctionRange
        }
    }

    func savePreset(_ preset: SelectablePreset) {
        switch(preset) {
        case .preMeal(let range):
            mutateLoopSettings { settings in
                settings.preMealTargetRange = range
            }
        case .custom(let preset):
            if let index = settings.overridePresets.firstIndex(where: { $0.id == preset.id }) {
                mutateLoopSettings { settings in
                    settings.overridePresets[index] = preset
                }
            }
        case .activity(let activity):
            if let index = settings.overridePresets.firstIndex(where: { $0.id == activity.preset.id }) {
                mutateLoopSettings { settings in
                    settings.overridePresets[index] = activity.preset
                }
            } else {
                mutateLoopSettings { settings in
                    settings.overridePresets.append(activity.preset)
                }
            }
        }
    }

    func createPreset(_ preset: TemporaryPreset) {
        mutateLoopSettings { settings in
            settings.overridePresets.append(preset)
        }
    }

    func deletePreset(_ preset: SelectablePreset) {
        guard preset.canBeDeleted else { return }
        
        switch(preset) {
        case .preMeal, .activity:
            break // cannot delete these
        case .custom(let preset):
            mutateLoopSettings { settings in
                settings.overridePresets = settings.overridePresets.filter { $0.id != preset.id }
            }
        }
    }
}

extension SettingsManager: SettingsProvider {
    var settings: StoredSettings { storedSettings }

    func executeSettingsQuery(fromQueryAnchor queryAnchor: SettingsStore.QueryAnchor?, limit: Int, completion: @escaping (SettingsStore.SettingsQueryResult) -> Void) {
        settingsStore!.executeSettingsQuery(fromQueryAnchor: queryAnchor, limit: limit, completion: completion)
    }
}

// MARK: - Settings stored by a build without profiles

extension SettingsManager {
    /// The fingerprint of every profile file whose profile is stored or was left out, by file name.
    static let fileTherapyProfilesHandledKey = "com.loopkit.Loop.TherapyProfileFilesHandled"
    /// True while the profile files are read again after a build without profiles stored the settings.
    static let fileTherapyProfilesReadAgainKey = "com.loopkit.Loop.TherapyProfileFilesReadAgain"
    private static let therapyProfilesStoredSettingsKey = "com.loopkit.Loop.TherapyProfilesStoredSettings"

    /// Remembers `settings` as the settings this build stored last.
    static func noteStoredWithTherapyProfiles(_ settings: StoredSettings, defaults: UserDefaults = .standard) {
        defaults.set(settings.syncIdentifier.uuidString, forKey: therapyProfilesStoredSettingsKey)
    }

    /// The sync identifier of the settings a build with profiles stored last, while their profiles wait to be restored.
    static let therapyProfilesRestorePendingKey = "com.loopkit.Loop.TherapyProfilesRestorePending"

    /// Has the profiles of the settings a build with profiles stored last restored when `latest`, the stored settings
    /// found at launch, hold no profiles and are other settings: a build without profiles stores settings that hold none.
    static func noteIfStoredWithoutTherapyProfiles(_ latest: StoredSettings?, defaults: UserDefaults = .standard) {
        guard let latest,
              let stored = defaults.string(forKey: therapyProfilesStoredSettingsKey),
              stored != latest.syncIdentifier.uuidString,
              latest.therapyProfiles.isEmpty,
              latest.activeProfileName == nil,
              defaults.string(forKey: therapyProfilesRestorePendingKey) == nil
        else {
            return
        }
        defaults.set(stored, forKey: therapyProfilesRestorePendingKey)
    }

    /// Restores the profiles and scheduled switches of the settings this build stored last, after a build without
    /// profiles stored settings that hold none. The settings store keeps settings for `LoopLocalCacheDurationDays`.
    /// When those settings hold no profiles, nothing is restored. The active profile stays active when its values equal
    /// the live settings. Otherwise the restored profile holding the live values becomes active, or else Default holds
    /// the live settings and becomes active and the restored Default is kept as Saved Default; every scheduled switch
    /// is then restored paused. When those settings are no longer stored, every profile file is read again.
    func restoreTherapyProfilesIfNeeded(alertIssuer: AlertIssuer? = nil, defaults: UserDefaults = .standard) async {
        guard let syncIdentifier = defaults.string(forKey: Self.therapyProfilesRestorePendingKey), !isRestoringTherapyProfiles, let settingsStore else {
            return
        }
        guard loopSettings.liveTherapyProfile != nil else {
            log.default("Stored profiles wait for therapy settings before they are restored")
            return
        }
        isRestoringTherapyProfiles = true
        defer { isRestoringTherapyProfiles = false }

        let source: StoredSettings?
        do {
            source = try await Self.storedSettings(settingsStore, syncIdentifier: syncIdentifier)
        } catch {
            log.error("Stored profiles not restored: %{public}@", String(describing: error))
            return
        }
        defaults.removeObject(forKey: Self.therapyProfilesRestorePendingKey)

        guard let live = loopSettings.liveTherapyProfile, loopSettings.therapyProfiles.isEmpty, loopSettings.activeProfileName == nil else {
            log.default("Profiles are stored again; earlier stored profiles are not restored")
            return
        }
        guard let source else {
            log.default("The settings stored last with profiles are no longer kept; the profile files are read again")
            defaults.removeObject(forKey: Self.fileTherapyProfilesHandledKey)
            defaults.set(true, forKey: Self.fileTherapyProfilesReadAgainKey)
            fileTherapyProfilesSettled = false
            return
        }
        guard !source.therapyProfiles.isEmpty || source.activeProfileName != nil,
              let sourceLive = TherapyProfile(name: TherapyProfiles.activeName(source.activeProfileName),
                                              glucoseTargetRangeSchedule: source.glucoseTargetRangeSchedule,
                                              carbRatioSchedule: source.carbRatioSchedule,
                                              basalRateSchedule: source.basalRateSchedule,
                                              insulinSensitivitySchedule: source.insulinSensitivitySchedule)
        else {
            log.default("The settings stored last held no profiles; nothing is restored")
            return
        }

        var profiles = TherapyProfiles.resolved(source.therapyProfiles, activeProfileName: source.activeProfileName, live: sourceLive)
        profiles = profiles.map { $0.withTimeZone(live.basalRateSchedule.timeZone) }
        var activeProfileName = source.activeProfileName
        var switches = source.scheduledSwitches
        var trigger = source.activeProfileSwitchTrigger
        let unchanged = sourceLive.hasSameValues(as: live)
        var note: String
        if unchanged {
            note = String(format: "%1$@ is the active profile.", TherapyProfiles.activeName(activeProfileName))
            if !switches.isEmpty {
                note += " Scheduled switches run again from now on; starts that passed while that version ran are not made up."
            }
        } else {
            switches = switches.map { entry in
                var entry = entry
                entry.paused = true
                return entry
            }
            trigger = nil
            if let match = profiles.first(where: { !$0.isDefault && $0.hasSameValues(as: live) }) {
                activeProfileName = match.name
                note = String(format: "The therapy settings changed while that version ran. They equal %1$@, which is the active profile.", match.name)
            } else {
                activeProfileName = nil
                note = "The therapy settings changed while that version ran. They are kept as Default, which is the active profile."
                if let index = profiles.firstIndex(where: \.isDefault) {
                    var savedDefault = profiles[index]
                    var liveDefault = live
                    liveDefault.name = TherapyProfile.defaultName
                    profiles[index] = liveDefault
                    if !savedDefault.hasSameValues(as: live) {
                        if profiles.count < TherapyProfileValidator.maximumProfileCount {
                            var name = "Saved Default"
                            var number = 2
                            while profiles.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                                name = "Saved Default \(number)"
                                number += 1
                            }
                            savedDefault.name = name
                            profiles.append(savedDefault)
                            note += String(format: " The Default from before is kept as %1$@.", name)
                        } else {
                            note += String(format: " The Default from before is not kept, because Loop keeps at most %1$d profiles.", TherapyProfileValidator.maximumProfileCount)
                        }
                    }
                }
            }
            if !switches.isEmpty {
                note += " All scheduled switches are paused."
            }
            note += " Review each profile in Settings > Profiles before you activate it" + (switches.isEmpty ? "." : ", and resume the scheduled switches you use.")
        }

        let names = profiles.filter { !$0.isDefault }.map(\.name)
        let storedDate = DateFormatter.localizedString(from: source.date, dateStyle: .medium, timeStyle: .short)
        let body = String(format: "A version of Loop without profiles has run on this phone, and Loop's settings held no profiles after it. The profiles and scheduled switches Loop stored on %1$@ are restored:\n\n%2$@\n\n%3$@", storedDate, names.joined(separator: "\n"), note)
        log.default("Restoring %d profiles and %d scheduled switches stored at %{public}@, active: %{public}@", profiles.count, switches.count, String(describing: source.date), TherapyProfiles.activeName(activeProfileName))
        mutateLoopSettings { settings in
            settings.therapyProfiles = profiles
            settings.activeProfileName = activeProfileName
            settings.scheduledSwitches = switches
            settings.scheduledSwitchesSettledAt = Date()
            settings.activeProfileSwitchTrigger = trigger
            settings.activeProfileSwitchRequest = trigger == .remote ? source.activeProfileSwitchRequest : nil
        }
        issueTherapyProfileAlert(alertIssuer, title: "Profiles Restored", body: body, alertIdentifier: "storedSettingsRestored")
    }

    /// The stored settings with `syncIdentifier`, searched newest first a page at a time off the main actor.
    private static func storedSettings(_ store: SettingsStore, syncIdentifier: String) async throws -> StoredSettings? {
        let pageSize = 50
        var end: Date?
        var seen: Set<UUID> = []
        while true {
            let pageEnd = end
            let page = try await Task.detached { try await store.getStoredSettings(end: pageEnd, limit: pageSize) }.value
            if let match = page.first(where: { $0.syncIdentifier.uuidString == syncIdentifier }) {
                return match
            }
            let unseen = page.filter { seen.insert($0.syncIdentifier).inserted }
            guard page.count == pageSize, !unseen.isEmpty, let last = page.last else {
                return nil
            }
            end = last.date
        }
    }

    func issueTherapyProfileAlert(_ alertIssuer: AlertIssuer?, title: String, body: String, alertIdentifier: String) {
        let content = Alert.Content(title: title, body: body, acknowledgeActionButtonLabel: "OK")
        let alert = Alert(identifier: Alert.Identifier(managerIdentifier: "TherapyProfiles", alertIdentifier: alertIdentifier),
                          foregroundContent: content,
                          backgroundContent: content,
                          trigger: .immediate)
        Task {
            await alertIssuer?.issueAlert(alert)
        }
    }
}

// MARK: - Profiles saved as files

extension SettingsManager {
    /// A profile saved by the earlier Profiles customization as `Documents/LoopProfile/*.json`.
    private struct FileTherapyProfile: Decodable {
        let name: String
        let correctionRange: GlucoseRangeSchedule
        let carbRatioSchedule: CarbRatioSchedule
        let basalRateSchedule: BasalRateSchedule
        let insulinSensitivitySchedule: InsulinSensitivitySchedule
        let sortOrder: Int?

        func therapyProfile(named name: String) -> TherapyProfile {
            TherapyProfile(name: name,
                           glucoseTargetRangeSchedule: correctionRange,
                           carbRatioSchedule: carbRatioSchedule,
                           basalRateSchedule: basalRateSchedule,
                           insulinSensitivitySchedule: insulinSensitivitySchedule)
        }
    }

    private static let fileTherapyProfileActiveNameKey = "currentProfileName"

    private static var fileTherapyProfileDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("LoopProfile")
    }

    /// Copies profiles saved as files by the earlier Profiles customization into the stored settings. The files and the
    /// earlier version's active profile name stay as they are, so the earlier version still finds its profiles. Each
    /// file is handled once per set of values: `fileTherapyProfilesHandledKey` holds the fingerprint of every file
    /// whose profile is stored or was left out. Names are changed to pass the name rules. A profile beyond the profile
    /// limit, with a name that can not be used, or with the name of a stored profile holding other values is named in
    /// one alert and left out. The saved active profile becomes active. When its values differ from the live settings it
    /// holds the live settings, its saved values are kept as a profile named Saved and its name when the profile limit
    /// allows, and an alert says so; the live settings stay unchanged. When the files are read again, the saved active
    /// profile becomes active only when its values equal the live settings.
    /// After a build without profiles stored the settings, every file is read again and an alert says so.
    func importFileTherapyProfilesIfNeeded(alertIssuer: AlertIssuer? = nil, defaults: UserDefaults = .standard) {
        guard !fileTherapyProfilesSettled, defaults.string(forKey: Self.therapyProfilesRestorePendingKey) == nil else {
            return
        }
        let files = ((try? FileManager.default.contentsOfDirectory(at: Self.fileTherapyProfileDirectory, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        guard !files.isEmpty else {
            defaults.removeObject(forKey: SettingsManager.fileTherapyProfilesReadAgainKey)
            fileTherapyProfilesSettled = true
            return
        }

        var savedFiles: [(fileName: String, profile: FileTherapyProfile)] = []
        for file in files {
            do {
                savedFiles.append((file.lastPathComponent, try JSONDecoder().decode(FileTherapyProfile.self, from: Data(contentsOf: file))))
            } catch {
                log.error("Profile file %{public}@ not imported: %{public}@", file.lastPathComponent, String(describing: error))
            }
        }
        savedFiles.sort { ($0.profile.sortOrder ?? 0) < ($1.profile.sortOrder ?? 0) }
        let saved = savedFiles.map(\.profile)

        let names = Self.importNames(for: saved.map(\.name))
        let storedProfiles = settingsStore?.latestSettings?.therapyProfiles ?? []
        let storedActiveName = settingsStore?.latestSettings?.activeProfileName
        var handled = defaults.dictionary(forKey: SettingsManager.fileTherapyProfilesHandledKey) as? [String: String] ?? [:]
        if let imported = fileTherapyProfilesImported, let stored = settingsStore?.latestSettings, stored.date >= imported.date {
            handled.merge(imported.fingerprints) { $1 }
            fileTherapyProfilesImported = nil
        }
        // A file is handled once its profile is stored, or once it has been left out. The saved active profile is stored
        // when it is active and a stored profile holds its values.
        var pending: [(fileName: String, profile: TherapyProfile, fingerprint: String)] = []
        for (file, name) in zip(savedFiles, names) {
            let profile = file.profile.therapyProfile(named: name)
            let fingerprint = profile.fingerprint(unit: .milligramsPerDeciliter) ?? ""
            guard handled[file.fileName] != fingerprint, fileTherapyProfilesImported?.fingerprints[file.fileName] != fingerprint else {
                continue
            }
            if storedProfiles.contains(where: { $0.name.lowercased() == name.lowercased() && $0.hasSameValues(as: profile) })
                || (storedActiveName?.lowercased() == name.lowercased() && storedProfiles.contains(where: { $0.hasSameValues(as: profile) }))
            {
                handled[file.fileName] = fingerprint
            } else {
                pending.append((file.fileName, profile, fingerprint))
            }
        }
        defaults.set(handled, forKey: SettingsManager.fileTherapyProfilesHandledKey)

        guard !pending.isEmpty else {
            guard fileTherapyProfilesImported == nil else {
                return
            }
            defaults.removeObject(forKey: SettingsManager.fileTherapyProfilesReadAgainKey)
            fileTherapyProfilesSettled = true
            log.default("Profiles saved as files are stored in the settings or left out; %d files are kept", files.count)
            return
        }

        guard let live = loopSettings.liveTherapyProfile else {
            log.default("Profiles saved as files wait for therapy settings before import")
            return
        }

        var profiles = TherapyProfiles.resolved(loopSettings.therapyProfiles, activeProfileName: loopSettings.activeProfileName, live: live)
        var imported: [String] = []
        var importedFingerprints: [String: String] = [:]
        var leftOut: [String] = []
        for file in pending {
            let profile = file.profile
            if let existing = profiles.first(where: { $0.name.lowercased() == profile.name.lowercased() }) {
                if !existing.hasSameValues(as: profile) {
                    log.error("Profile file %{public}@ not imported: a profile with that name exists", profile.name)
                    leftOut.append(profile.name)
                    handled[file.fileName] = file.fingerprint
                }
                continue
            }
            guard profiles.count < TherapyProfileValidator.maximumProfileCount else {
                log.error("Profile file %{public}@ not imported: Loop keeps at most %d profiles", profile.name, TherapyProfileValidator.maximumProfileCount)
                leftOut.append(profile.name)
                handled[file.fileName] = file.fingerprint
                continue
            }
            do {
                _ = try TherapyProfileValidator.validateName(profile.name, isDefault: false, existingNames: profiles.map(\.name))
                profiles.append(profile)
                imported.append(profile.name)
                importedFingerprints[file.fileName] = file.fingerprint
            } catch {
                log.error("Profile file %{public}@ not imported: %{public}@", profile.name, error.localizedDescription)
                leftOut.append(profile.name)
                handled[file.fileName] = file.fingerprint
            }
        }
        if !leftOut.isEmpty {
            defaults.set(handled, forKey: SettingsManager.fileTherapyProfilesHandledKey)
            let body = String(format: "These profiles saved by the earlier version of Profiles were not copied into Loop's settings, because Loop keeps at most %1$d profiles, or the name can not be used or is already taken. Their files are kept on this phone, in Loop's LoopProfile folder:\n\n%2$@", TherapyProfileValidator.maximumProfileCount, leftOut.joined(separator: "\n"))
            issueTherapyProfileAlert(alertIssuer, title: "Profiles Not Moved", body: body, alertIdentifier: "fileImport")
        }
        guard !imported.isEmpty else {
            return
        }

        var activeProfileName = loopSettings.activeProfileName
        let readAgain = defaults.bool(forKey: SettingsManager.fileTherapyProfilesReadAgainKey)
        if activeProfileName == nil,
           let currentName = defaults.string(forKey: Self.fileTherapyProfileActiveNameKey),
           let index = saved.firstIndex(where: { $0.name == currentName }),
           imported.contains(names[index]),
           let currentIndex = profiles.firstIndex(where: { $0.name == names[index] })
        {
            var current = profiles[currentIndex]
            if current.hasSameValues(as: live) {
                activeProfileName = current.name
            } else if !readAgain {
                // The earlier version kept its active profile while the therapy settings differed from it. That profile
                // stays active with the therapy settings in use, and its saved values are kept under another name.
                let savedValues = current
                current = live
                current.name = savedValues.name
                profiles[currentIndex] = current
                activeProfileName = current.name
                var body = String(format: "%1$@ was the active profile in the earlier version of Profiles and is the active profile now. The therapy settings Loop uses differed from the values saved for %1$@, so %1$@ now holds the therapy settings in use. Loop's therapy settings are unchanged.", current.name)
                if let savedName = Self.savedCopyName(for: savedValues.name, existingNames: profiles.map(\.name)) {
                    var copy = savedValues
                    copy.name = savedName
                    profiles.append(copy)
                    body += String(format: "\n\nThe values saved earlier for %1$@ are kept as the profile %2$@.", current.name, savedName)
                } else {
                    body += String(format: "\n\nThe values saved earlier for %1$@ are not kept as a profile, because Loop keeps at most %2$d profiles. Their file is kept on this phone, in Loop's LoopProfile folder.", current.name, TherapyProfileValidator.maximumProfileCount)
                }
                log.default("Profile %{public}@ saved as a file differs from the live settings; it holds the live settings and is active", current.name)
                issueTherapyProfileAlert(alertIssuer, title: "Active Profile Moved", body: body, alertIdentifier: "fileImportActive")
            }
        }

        if readAgain {
            defaults.removeObject(forKey: SettingsManager.fileTherapyProfilesReadAgainKey)
            let body = String(format: "A version of Loop without these profiles has run on this phone, and Loop's settings held no profiles after it. The profiles saved by the earlier version of Profiles were read again from its files:\n\n%1$@\n\nProfiles created, changed or deleted in Settings > Profiles, and all scheduled switches, are not included. Review each profile in Settings > Profiles before you activate it, and set up scheduled switches again if you use them.", imported.joined(separator: "\n"))
            issueTherapyProfileAlert(alertIssuer, title: "Profiles Restored", body: body, alertIdentifier: "fileImportReadAgain")
        }

        log.default("Importing %d profiles saved as files, active: %{public}@", imported.count, TherapyProfiles.activeName(activeProfileName))
        fileTherapyProfilesImported = (Date(), importedFingerprints.merging(fileTherapyProfilesImported?.fingerprints ?? [:]) { first, _ in first })
        mutateLoopSettings { settings in
            settings.therapyProfiles = profiles
            settings.activeProfileName = activeProfileName
        }
    }

    /// "Saved" and `name`, shortened and numbered to pass the name rules, or nil when Loop holds the most profiles.
    private static func savedCopyName(for name: String, existingNames: [String]) -> String? {
        guard existingNames.count < TherapyProfileValidator.maximumProfileCount else {
            return nil
        }
        let base = String("Saved \(name)".prefix(28)).trimmingCharacters(in: .whitespaces)
        var unique = base
        var number = 2
        while existingNames.contains(where: { $0.caseInsensitiveCompare(unique) == .orderedSame }) {
            unique = "\(base) \(number)"
            number += 1
        }
        return (try? TherapyProfileValidator.validateName(unique, isDefault: false, existingNames: existingNames)) != nil ? unique : nil
    }

    /// Names that pass the name rules: trimmed, at most 32 characters, no "." or leading "$", not Default, and unique.
    private static func importNames(for fileNames: [String]) -> [String] {
        var names: [String] = []
        for fileName in fileNames {
            var name = fileName.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ".", with: ",")
            while name.hasPrefix("$") {
                name.removeFirst()
            }
            if name.isEmpty || name.caseInsensitiveCompare(TherapyProfile.defaultName) == .orderedSame {
                name = "Saved " + (name.isEmpty ? "profile" : name)
            }
            name = String(name.prefix(28)).trimmingCharacters(in: .whitespaces)
            var unique = name
            var number = 2
            while names.contains(where: { $0.caseInsensitiveCompare(unique) == .orderedSame }) {
                unique = "\(name) \(number)"
                number += 1
            }
            names.append(unique)
        }
        return names
    }
}

extension SettingsManager {
    static var placeholder: SettingsManager {
        .init(
            cacheStore: .controllerInLocalDirectory(),
            expireAfter: .hours(1),
            alertMuter: .init()
        )
    }
}

// MARK: - SettingsStoreDelegate
extension SettingsManager: SettingsStoreDelegate {
    nonisolated func settingsStoreHasUpdatedSettingsData(_ settingsStore: SettingsStore) {
        Task {
            await remoteDataServicesManager?.triggerUpload(for: .settings)
        }
    }
}

private extension NotificationSettings {

    init(_ notificationSettings: UNNotificationSettings, temporaryMuteAlertsSetting: TemporaryMuteAlertSetting) {
        let timeSensitiveSetting: NotificationSettings.NotificationSetting
        let scheduledDeliverySetting: NotificationSettings.NotificationSetting

        timeSensitiveSetting = NotificationSettings.NotificationSetting(notificationSettings.timeSensitiveSetting)
        scheduledDeliverySetting = NotificationSettings.NotificationSetting(notificationSettings.scheduledDeliverySetting)

        self.init(authorizationStatus: NotificationSettings.AuthorizationStatus(notificationSettings.authorizationStatus),
                  soundSetting: NotificationSettings.NotificationSetting(notificationSettings.soundSetting),
                  badgeSetting: NotificationSettings.NotificationSetting(notificationSettings.badgeSetting),
                  alertSetting: NotificationSettings.NotificationSetting(notificationSettings.alertSetting),
                  notificationCenterSetting: NotificationSettings.NotificationSetting(notificationSettings.notificationCenterSetting),
                  lockScreenSetting: NotificationSettings.NotificationSetting(notificationSettings.lockScreenSetting),
                  carPlaySetting: NotificationSettings.NotificationSetting(notificationSettings.carPlaySetting),
                  alertStyle: NotificationSettings.AlertStyle(notificationSettings.alertStyle),
                  showPreviewsSetting: NotificationSettings.ShowPreviewsSetting(notificationSettings.showPreviewsSetting),
                  criticalAlertSetting: NotificationSettings.NotificationSetting(notificationSettings.criticalAlertSetting),
                  providesAppNotificationSettings: notificationSettings.providesAppNotificationSettings,
                  announcementSetting: NotificationSettings.NotificationSetting(notificationSettings.announcementSetting),
                  timeSensitiveSetting: timeSensitiveSetting,
                  scheduledDeliverySetting: scheduledDeliverySetting,
                  temporaryMuteAlertsSetting: temporaryMuteAlertsSetting
        )
    }
}
