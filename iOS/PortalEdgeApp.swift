import AVFoundation
import Photos
import SwiftUI

@main
struct PortalEdgeApp: App {
    var body: some Scene {
        WindowGroup { PortalEdgeRoot() }
    }
}

private struct PortalEdgeRoot: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.displayScale) private var displayScale
    @Environment(\.openURL) private var openURL
    @Environment(\.isEnabled) private var isEnabled
    @AppStorage(PortalTheme.preferenceKey) private var theme = PortalTheme.auto
    @AppStorage("hasSeenPairingCube") private var hasSeenPairingCube = false
    @AppStorage("pairingCubeAssetID") private var pairingCubeAssetID = ""
    @AppStorage("pairingCubeFile") private var pairingCubeFile = Data()
    @AppStorage("pendingPairingCubeSave") private var pendingPairingCubeSave = false
    @ScaledMetric(relativeTo: .subheadline) private var fileCaptionHeight: CGFloat = 82
    @StateObject private var link = PortalLink(role: .phone)
    @StateObject private var outgoing = PhoneOutgoingTransfer()
    @StateObject private var phoneLink: PortalLink
    @StateObject private var phonePairing: PhonePeerPairing
    @State private var phonePairingMode: PhonePeerCube.Mode?
    @State private var phonePairingClosing = false
    private var phonePairingPresented: Bool { phonePairingMode != nil }
    private var pairingPresented: Bool { cubePresented || phonePairingPresented }
    @State private var phoneDropReady = false
    @State private var incomingPhonePortalVisible = false
    @State private var incomingPairingCube: IncomingPairingCube?
    @State private var parkedPairingCubeSource: (id: Data, source: PairingCubeDragSource)?

    init() {
        let phoneLink = PortalLink(role: .phone, phonePeer: true)
        _phoneLink = StateObject(wrappedValue: phoneLink)
        _phonePairing = StateObject(wrappedValue: PhonePeerPairing(link: phoneLink))
    }
    @State private var photoAuthorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    @State private var requestingPhotoAuthorization = false
    @State private var selection = Section.photos
    @State private var headerHeight: CGFloat = 96
    @State private var headerBottom: CGFloat?
    @State private var fileDropReady = false
    @State private var cubePresented = false
    @State private var cubeImport: Task<SavedPairingCube, Error>?
    @State private var viewingPhoto = false
    @State private var photoChromeOpacity = 1.0
    @State private var photoChromeFadeDuration: TimeInterval = 0
    @State private var photosReselected: UUID?
    @State private var filesReselected: UUID?
    @State private var cameraPresented = false
    @State private var requestingCamera = false
    @State private var pendingCameraImage: UIImage?
    @State private var capture: PortalCapture?
    @State private var cameraIssue: CameraIssue?
    @State private var fileArrivals: [PortalLink.PreviewArrival] = []
    @State private var photoArrivals: [PortalLink.PreviewArrival] = []
    @State private var visibleSection: Section?
    @State private var incomingSection: Section?
    @State private var incomingPortalVisible = false
    @State private var queuedArrivals: [PortalLink.PreviewArrival] = []
    @State private var fileNotice: FileNotice?
    @State private var fileEntries: [PortalFileEntry]?
    @State private var fileIssue: String?
    @State private var fileDragUsesFooter = false
    @State private var notificationSetup: NotificationSetupRequest?
    @State private var notificationSetupMessage: String?

    private struct NotificationSetupRequest: Identifiable {
        let id = UUID()
        let data: Data
    }

    private struct IncomingPairingCube {
        enum Origin: Equatable {
            case mac(UUID)
            case phone(Data)
        }

        let origin: Origin
        let flight: PairingCubeFlight
    }

    private enum Section: Hashable {
        case photos, files, clipboard

        var title: LocalizedStringResource {
            switch self {
            case .photos: "Photos"
            case .files: "Files"
            case .clipboard: "Clipboard"
            }
        }

        var image: String {
            switch self {
            case .photos: "photo.on.rectangle"
            case .files: "folder"
            case .clipboard: "clipboard"
            }
        }

        var colorScheme: ColorScheme? { self == .photos ? .dark : nil }

        var tabLabel: some View {
            Label { Text(title) } icon: { Image(systemName: image) }
        }
    }

    var body: some View {
        Group {
            if hasPhotoAccess {
                workspace
            } else {
                photoAccessScreen
            }
        }
        .background {
            if headerScheme == .dark { Color.black.ignoresSafeArea() }
        }
        .preferredColorScheme(headerScheme ?? theme.colorScheme)
        .portalStatusBarAppearance(pairingPresented ? .dark : headerScheme)
        .onChange(of: scenePhase, initial: true) { _, phase in
            photoAuthorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            updateActivity(for: phase)
        }
        .onChange(of: hasPhotoAccess) { _, _ in updateActivity(for: scenePhase) }
        .onChange(of: theme) { _, theme in theme.syncSharedPreference() }
        .onOpenURL(perform: receiveNotificationSetup)
        .task(id: notificationSetup?.id) {
            if let request = notificationSetup { await connectNotifications(request) }
        }
        .onReceive(link.webPushSetupResult) { result in
            guard notificationSetup?.id == result.id else { return }
            notificationSetup = nil
            notificationSetupMessage = result.accepted
                ? String(localized: "You’ll get a notification when files are waiting on this Mac.")
                : String(localized: "Couldn’t connect. In the Portal web app, turn off notifications and enable them again.")
        }
        .alert("iPhone Notifications", isPresented: Binding(
            get: { notificationSetupMessage != nil },
            set: { if !$0 { notificationSetupMessage = nil } }
        )) {
            Button("Done", role: .cancel) { notificationSetupMessage = nil }
        } message: {
            Text(notificationSetupMessage ?? "")
        }
    }

    private func receiveNotificationSetup(_ url: URL) {
        guard url.scheme == "portal-edge", url.host == "notifications",
              url.user == nil, url.password == nil, url.port == nil, url.path.isEmpty, url.query == nil,
              let fragment = url.fragment, fragment.count <= 5_462 else { return }
        let base64 = fragment.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let padded = base64 + String(repeating: "=", count: (4 - base64.count % 4) % 4)
        guard let data = Data(base64Encoded: padded), (1...4_096).contains(data.count) else { return }
        notificationSetupMessage = nil
        notificationSetup = NotificationSetupRequest(data: data)
    }

    private func connectNotifications(_ request: NotificationSetupRequest) async {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(15)
        var sent = false
        while !Task.isCancelled, clock.now < deadline {
            if link.status == .connected {
                guard link.supportsWebPushSetup else {
                    notificationSetup = nil
                    notificationSetupMessage = String(localized: "Update Portal on your Mac, then try again.")
                    return
                }
                if !sent { sent = link.sendWebPushRegistration(request.data, id: request.id) }
            } else {
                sent = false
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
        guard !Task.isCancelled, notificationSetup?.id == request.id else { return }
        notificationSetup = nil
        notificationSetupMessage = String(localized: "Open Portal on your paired Mac and connect both devices to the same network, then try again.")
    }

    private var hasPhotoAccess: Bool { PortalLink.allowsPhonePhotoAccess(photoAuthorization) }

    private var photoAccessScreen: some View {
        ZStack {
            Color(uiColor: .systemGroupedBackground).ignoresSafeArea()
            if photoAuthorization == .restricted {
                Text("Photos access is restricted.").foregroundStyle(.secondary)
            } else {
                PortalFooterAction(label: "Allow Photo Access", symbol: "photo.on.rectangle", action: requestPhotoAccess)
                    .disabled(requestingPhotoAuthorization)
            }
        }
    }

    private func requestPhotoAccess() {
        let current = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        photoAuthorization = current
        if current == .notDetermined, !requestingPhotoAuthorization {
            requestingPhotoAuthorization = true
            Task {
                photoAuthorization = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
                requestingPhotoAuthorization = false
            }
        } else if current == .denied, let url = URL(string: UIApplication.openSettingsURLString) {
            openURL(url)
        }
    }

    private var workspace: some View {
        Group {
            GeometryReader { screen in
                let safeArea = screen.safeAreaInsets
                let visible = screen.frame(in: .global)
                let barInset = tabBarInset(bottomSafeArea: safeArea.bottom) - safeArea.bottom
                let portalHeaderBottom = pairingPresented || hidesNavigation ? nil : headerBottom
                ZStack {
                    PortalSurface(fileDropReady: $phoneDropReady, link: phoneLink, rightEdge: true,
                                  tabReady: selection == visibleSection,
                                  incomingTabReady: incomingSection == nil ||
                                  (selection == incomingSection && visibleSection == incomingSection),
                                  headerBottom: portalHeaderBottom, footerClearance: 0, selectIncomingTab: beginIncomingDrag,
                                  onIncomingVisibilityChanged: { incomingPhonePortalVisible = $0 },
                                  heldPreviewPull: pendingHeldPhonePreview?.pull) { phonePortal, phoneEffects in
                        PortalSurface(fileDropReady: $fileDropReady, link: link, tabReady: selection == visibleSection,
                                      incomingTabReady: incomingSection == nil ||
                                      (selection == incomingSection && visibleSection == incomingSection),
                                      headerBottom: portalHeaderBottom,
                                      footerClearance: tabInsets(safeArea: safeArea, fullscreen: false).bottom + PortalFooterAction.diameter,
                                      selectIncomingTab: beginIncomingDrag,
                                      onIncomingVisibilityChanged: incomingVisibilityChanged) { portal, effects in
                            let quietEffects = PortalEffects(frame: .init(), flash: nil,
                                                             bottomUsesFooter: false, bottomPromptReady: false,
                                                             isBurningItem: false)
                            navigationHeader {
                                tabs(portal: portal, effects: cubePresented ? quietEffects : effects,
                                     phone: PhonePortalRoute(link: phoneLink, controls: phonePortal, openSetup: openPhonePairing),
                                     phoneEffects: phonePairingPresented || cubePresented ? quietEffects : phoneEffects,
                                     safeArea: safeArea)
                                    .background(Color(uiColor: .systemGroupedBackground))
                                    .ignoresSafeArea()
                            }
                            .safeAreaPadding(.top, safeArea.top)
                            .allowsHitTesting(!cubePresented && !phonePairingPresented)
                            .accessibilityHidden(cubePresented || phonePairingPresented)
                            .overlay {
                                ZStack {
                                    effects.headerLight
                                    phoneEffects.headerLight
                                }
                                .ignoresSafeArea()
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                            }
                            .overlay {
                                if pendingHeldPhonePreview != nil, !cubePresented, selection == .clipboard {
                                    phoneEffects.environment(\.portalTabActive, true)
                                        .ignoresSafeArea()
                                }
                            }
                            .overlay {
                                if cubePresented {
                                    PortalPairingCube(link: link, phoneLink: phoneLink, macPortal: portal,
                                                      phonePortal: phonePortal,
                                                      effects: effects, phoneEffects: phoneEffects,
                                                      connect: { side, pose, pull in
                                                          connectWithCube(to: side, pose: pose, pull: pull, source: nil)
                                                      },
                                                      warmDiscovery: warmPairingCubeDiscovery,
                                                      trackPreview: trackPairingCubePreview,
                                                      dismiss: closePairing,
                                                      macCubeInFlight: incomingPairingCube?.origin == link.phoneTrial.map { .mac($0.id) } &&
                                                        incomingPairingCube != nil,
                                                      startMacFlight: startMacCubeFlight,
                                                      landReturnedCube: landReturnedCube)
                                    .transition(.identity)
                                    .ignoresSafeArea()
                                }
                            }
                            .overlay {
                                if let mode = phonePairingMode ?? automaticPhonePairingMode {
                                    PhonePeerCube(pairing: phonePairing, portal: phonePortal, effects: phoneEffects,
                                                  mode: mode, closing: phonePairingClosing,
                                                  heldPreview: phonePairingMode == nil ? pendingHeldPhonePreview : nil,
                                                  allowsIncomingGrip: phonePairingMode == .receiving,
                                                  close: phonePairing.dismissPresentation, dismiss: dismissPhonePairing,
                                                  requestClose: closePairing,
                                                  onIncomingRelease: { id, center, width, angle in
                                                      startPhoneCubeFlight(id, at: center, width: width, angle: angle, in: visible)
                                                  }, onIncomingAbort: abortPhoneCubeFlight,
                                                  onOutgoingReturn: returnOutgoingPairingCube)
                                        .ignoresSafeArea()
                                }
                            }
                            .overlay {
                                if let flight = incomingPairingCube?.flight, !galleryShowsIncomingPairingCube {
                                    FlyingPairingCube(flight: flight)
                                        .ignoresSafeArea()
                                }
                            }
                        }
                    }
                    .ignoresSafeArea()
                    .zIndex(cubePresented || phonePairingPresented ? 1 : 0)

                    Color.clear
                        .frame(width: visible.width, height: visible.height)
                        .allowsHitTesting(false)
                        .overlay(alignment: .bottomLeading) {
                            if outgoing.isActive && !showsTransferPreview {
                                transferStatus
                                    .padding(.leading, 16)
                                    .padding(.bottom, barInset + 14)
                            }
                        }
                        .overlay(alignment: .bottom) {
                            if let fileNotice, !hidesNavigation {
                                Label(fileNotice.text, systemImage: fileNotice.symbol)
                                    .font(.subheadline.weight(.semibold))
                                    .lineLimit(2)
                                    .padding(.horizontal, 15)
                                    .padding(.vertical, 10)
                                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                                    .padding(.horizontal, 16)
                                    .padding(.bottom, barInset + 16)
                                    .allowsHitTesting(false)
                            }
                        }
                }
                .overlayPreferenceValue(PortalStatusControlAnchor.self) { anchor in
                    GeometryReader { overlay in
                        if let anchor {
                            let position = overlay[anchor]
                            statusControl
                                .position(x: position.midX, y: position.midY)
                        }
                    }
                }
                .task(priority: .utility) {
                    let insets = tabInsets(safeArea: safeArea, fullscreen: false)
                    let viewportHeight = visible.height + safeArea.top + safeArea.bottom -
                        insets.top - insets.bottom - PortalFooterAction.reservedHeight
                    await prepareFiles(width: visible.width, viewportHeight: viewportHeight)
                }
            }
            .ignoresSafeArea(.keyboard, edges: .bottom)
            .environmentObject(outgoing)
            .fullScreenCover(isPresented: $cameraPresented, onDismiss: photoCaptured) {
                PortalCameraPicker { image in
                    pendingCameraImage = image
                    cameraPresented = false
                }
                .ignoresSafeArea()
            }
            .alert("Camera", isPresented: Binding(
                get: { cameraIssue != nil }, set: { if !$0 { cameraIssue = nil } }
            ), presenting: cameraIssue) { issue in
                if issue == .permissionDenied {
                    Button("Open Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }
                }
                Button("OK", role: .cancel) {}
            } message: { issue in
                Text(issue.message)
            }
            .alert(outgoing.failure?.toPhone == true ? "Couldn’t send to iPhone" : "Couldn’t send to Mac", isPresented: Binding(
                get: { outgoing.failure != nil },
                set: { if !$0 { outgoing.clearFailure() } }
            ), presenting: outgoing.failure) { _ in
                Button("OK", role: .cancel) {}
            } message: { failure in
                Text(failure.message)
            }
            .onReceive(link.setupRequested) {
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(350))
                    if link.needsPairing, scenePhase == .active { presentPairingCube() }
                }
            }
            .onReceive(link.pairingCompleted) {
                if link.phoneTrial?.isPairing == true { pendingPairingCubeSave = true }
            }
            .onReceive(link.pairingForgotten) { _ in
                outgoing.cancel(for: link, toPhone: false)
                cubePresented = false
            }
            .onReceive(link.pairingForgottenLocally) { presentPairingCube() }
            .onChange(of: link.isTransferring, initial: true) { _, _ in refreshIdleTimer(phase: scenePhase) }
            .onChange(of: link.phoneTrial?.stage) { _, stage in
                refreshIdleTimer(phase: scenePhase)
                if stage == .ready, case .mac? = incomingPairingCube?.origin { incomingPairingCube = nil }
            }
            .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
            .onReceive(link.previewArrivals, perform: receiveArrivals)
            .onReceive(phoneLink.previewArrivals, perform: receiveArrivals)
            .onReceive(phoneLink.fileReception, perform: showFileNotice)
            .onChange(of: pendingPhoneInvitation, initial: true) { _, offerID in
                if offerID != nil { presentIncomingPhoneInvitation() }
            }
            .onReceive(phoneLink.pairingForgotten) { _ in
                outgoing.cancel(for: phoneLink, toPhone: true)
            }
            .onReceive(phoneLink.pairingForgottenLocally) { presentPairingCube() }
            .onChange(of: phoneLink.isTransferring) { _, _ in refreshIdleTimer(phase: scenePhase) }
            .onChange(of: phonePairingPresented) { _, _ in refreshIdleTimer(phase: scenePhase) }
            .task(id: phonePairing.receivedCube?.id) {
                guard hasPhotoAccess, let cube = phonePairing.receivedCube else { return }
                pendingPairingCubeSave = true
                await landPhoneCube(cube)
            }
            .onChange(of: pairingCubeInArrivalQueue) { wasQueued, queued in
                if wasQueued && !queued { incomingPairingCube = nil }
            }
            .onChange(of: photoArrivals.isEmpty) { _, empty in
                if empty { presentQueuedArrivals() }
            }
            .onChange(of: selection, initial: true) { _, section in
                link.setClipboardTabVisible(section == .clipboard)
            }
            .onChange(of: outgoing.retraction?.id) { _, id in
                guard let id, let retraction = outgoing.retraction else { return }
                let source: Section = retraction.preview.source == .photos ? .photos : .files
                if !showTransferSource(source) { outgoing.finishRetraction(id) }
            }
            .onChange(of: link.clipboardActivity) { _, activity in
                if activity == .waiting { AccessibilityNotification.Announcement("Waiting for Mac").post() }
            }
            .onChange(of: link.clipboardNotice?.id) { _, _ in
                if let notice = link.clipboardNotice { AccessibilityNotification.Announcement(notice.text).post() }
            }
            .sensoryFeedback(trigger: link.clipboardNotice?.id) { _, _ in
                guard link.clipboardNotice?.success == true else { return nil }
                return link.clipboardDrag?.releasedAt != nil ? .impact(flexibility: .rigid, intensity: 1) : .success
            }
            .task(id: link.clipboardNotice?.id) {
                guard let id = link.clipboardNotice?.id else { return }
                do { try await Task.sleep(for: .seconds(4)) } catch { return }
                link.dismissClipboardNotice(id)
            }
            .onReceive(link.fileReception, perform: showFileNotice)
            .onReceive(link.photoFallbackNotices, perform: showPhotoFallbackNotice)
            .task(id: fileNotice?.id) {
                guard fileNotice != nil else { return }
                do { try await Task.sleep(for: .seconds(4)) } catch { return }
                fileNotice = nil
            }
        }
    }

    private func updateActivity(for phase: ScenePhase) {
        if phase == .active {
            let current = PortalTheme.settingsPreference
            if theme != current { theme = current }
            current.syncSharedPreference()
        }

        let allowsPortals = hasPhotoAccess && phase != .background
        if !allowsPortals {
            incomingPairingCube = nil
            if !hasPhotoAccess {
                selection = .photos
                phonePairing.setDiscoveryActive(false, announcesWithdrawal: false)
                outgoing.cancel(for: link, toPhone: false)
                outgoing.cancel(for: phoneLink, toPhone: true)
                cubeImport?.cancel()
                cubePresented = false
                cameraPresented = false
                pendingCameraImage = nil
                capture = nil
                cameraIssue = nil
                viewingPhoto = false
                photoChromeOpacity = 1
                fileDropReady = false
                phoneDropReady = false
                fileDragUsesFooter = false
                visibleSection = nil
                fileNotice = nil
            } else {
                phonePairing.setDiscoveryActive(false)
            }
            outgoing.appDidEnterBackground()
            dismissPhonePairing()
        }
        let foreground = phase != .background
        link.setActive(foreground)
        phoneLink.setActive(foreground)
        link.setMacCubeDiscoveryActive(allowsPortals)
        if allowsPortals { phonePairing.setDiscoveryActive(true) }

        if hasPhotoAccess, phase == .active {
            outgoing.appDidEnterForeground()
            if !hasSeenPairingCube {
                hasSeenPairingCube = true
                if let assetID = link.previouslySavedMacCubeAssetID { pairingCubeAssetID = assetID }
                if link.needsPairing && phoneLink.needsPairing { presentPairingCube() }
            }
            if pendingPairingCubeSave, link.phoneTrial?.stage != .returned {
                Task { _ = await savePairingCube(Self.cubeArtwork) }
            }
        }

        if !allowsPortals {
            incomingSection = nil
            incomingPortalVisible = false
            incomingPhonePortalVisible = false
            photoArrivals = []
            fileArrivals = []
            queuedArrivals = []
        }
        refreshIdleTimer(phase: phase)
    }

    private var hidesNavigation: Bool { selection == .photos && viewingPhoto }
    private var navigationOpacity: Double { selection == .photos ? photoChromeOpacity : 1 }

    private func updatePhotoChrome(_ opacity: Double, duration: TimeInterval) {
        guard photoChromeOpacity != opacity else { return }
        let fade = reduceMotion && duration > 0 ? min(0.16, duration) : duration
        withAnimation(fade > 0 ? .easeInOut(duration: fade) : nil) {
            photoChromeOpacity = opacity
            photoChromeFadeDuration = fade
        }
    }

    private var headerScheme: ColorScheme? {
        (hasPhotoAccess ? selection : .photos).colorScheme
    }

    @ViewBuilder
    private func tabs(portal: PortalControls, effects: PortalEffects, phone: PhonePortalRoute,
                      phoneEffects: PortalEffects, safeArea: EdgeInsets) -> some View {
        let dragUsesFooter = effects.bottomUsesFooter || (selection == .files && fileDragUsesFooter)
        let tabs = TabView(selection: Binding(get: { selection }, set: { section in
            if !dragUsesFooter && !hidesNavigation { selectTab(section) }
        })) {
            tabContent(.photos, safeArea: safeArea, dragUsesFooter: dragUsesFooter) { insets in
                PortalGallery(link: link, safeArea: insets, portal: portal, effects: effects,
                              phone: phone, phoneEffects: phoneEffects,
                              pairingCubeAssetID: pairingCubeAssetID, connectWithCube: connectWithCube,
                              warmPairingDiscovery: warmPairingCubeDiscovery, trackPairingPreview: trackPairingCubePreview,
                              arrivals: $photoArrivals, transitArrivals: queuedArrivals,
                              pairingCubeFlight: incomingPairingCube?.flight, chromeOpacity: photoChromeOpacity,
                              onViewerVisibilityChanged: { viewingPhoto = $0 },
                              onViewerChromeChanged: updatePhotoChrome,
                              reselectToken: photosReselected,
                              capture: capture, onRequestCamera: requestCamera,
                              onCaptureHandled: { if capture?.id == $0 { capture = nil } })
            }
            .toolbarColorScheme(Section.photos.colorScheme, for: .tabBar)
            .toolbarBackground(.visible, for: .tabBar)
            .tabItem { Section.photos.tabLabel }
            .tag(Section.photos)

            tabContent(.files, safeArea: safeArea, dragUsesFooter: dragUsesFooter) { insets in
                PortalFiles(link: link, safeArea: insets, portal: portal, effects: effects,
                            phone: phone, phoneEffects: phoneEffects,
                            arrivals: fileArrivals, transitArrivals: queuedArrivals, pairingCubeFlight: incomingPairingCube?.flight,
                            reselectToken: filesReselected, isPairingCube: isPairingCube,
                            connectWithCube: connectWithCube, warmPairingDiscovery: warmPairingCubeDiscovery,
                            trackPairingPreview: trackPairingCubePreview, captionHeight: fileCaptionHeight,
                            loadedEntries: $fileEntries, issue: $fileIssue, dragUsesFooter: $fileDragUsesFooter) { ids in
                    let finished = Set(ids)
                    fileArrivals.removeAll { finished.contains($0.preview.id) }
                    presentQueuedArrivals()
                }
            }
            .tabItem { Section.files.tabLabel }
            .tag(Section.files)

            tabContent(.clipboard, safeArea: safeArea, dragUsesFooter: dragUsesFooter) { insets in
                PortalClipboard(link: link, portal: portal, effects: effects, safeArea: insets, screenTopInset: safeArea.top)
            }
            .tabItem { Section.clipboard.tabLabel }
            .tag(Section.clipboard)
        }
        .tint(selection == .photos ? .white : .primary)
        if #available(iOS 26, *) {
            tabs
                .tabBarMinimizeBehavior(.never)
                .disabled(tabSelectionLocked)
        } else {
            tabs
        }
    }

    private func tabContent<Content: View>(_ section: Section, safeArea: EdgeInsets, dragUsesFooter: Bool,
                                           @ViewBuilder content: @escaping (EdgeInsets) -> Content) -> some View {
        let fullscreen = section == .photos && hidesNavigation
        let active = section == selection
        return content(tabInsets(safeArea: safeArea, fullscreen: fullscreen))
            .transformEnvironment(\.colorScheme) { if let scheme = section.colorScheme { $0 = scheme } }
            .environment(\.isEnabled, isEnabled)
            .environment(\.portalTabActive, section == selection && section == visibleSection)
            .transformEnvironment(\.phonePortalRipple) { ripple in
                if section != selection || section != visibleSection { ripple = .defaultValue }
            }
            .background {
                if section == selection && section != visibleSection {
                    // Wait for a display tick in the newly mounted tab before drawing remote effects.
                    TimelineView(.animation) { tick in
                        Color.clear.onChange(of: tick.date) { _, _ in
                            if selection == section { visibleSection = section }
                        }
                    }
                }
            }
            .onDisappear { if visibleSection == section { visibleSection = nil } }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .ignoresSafeArea()
            .background {
                if active {
                    PortalTabBarFade(opacity: navigationOpacity, duration: photoChromeFadeDuration,
                                     hiddenForBurn: dragUsesFooter,
                                     interactive: !fullscreen && !dragUsesFooter,
                                     interfaceStyle: section == .photos ? .dark : .unspecified)
                        .frame(width: 0, height: 0)
                }
            }
    }

    private func tabInsets(safeArea: EdgeInsets, fullscreen: Bool) -> EdgeInsets {
        EdgeInsets(top: safeArea.top + (fullscreen ? 0 : headerHeight),
                   leading: safeArea.leading,
                   bottom: tabBarInset(bottomSafeArea: safeArea.bottom) + PortalFooterAction.spacing + PortalFooterAction.contentPadding,
                   trailing: safeArea.trailing)
    }

    private func prepareFiles(width: CGFloat, viewportHeight: CGFloat) async {
        guard fileEntries == nil else { return }
        do {
            let files = try await PortalFileLibrary.shared.files()
            guard !Task.isCancelled, fileEntries == nil else { return }
            fileEntries = files
            await PortalFiles.prewarm(files, width: width, viewportHeight: viewportHeight,
                                      captionHeight: fileCaptionHeight, scale: displayScale)
        } catch {
            guard !Task.isCancelled, fileEntries == nil else { return }
            fileEntries = []
            fileIssue = error.localizedDescription
        }
    }

    private func tabBarInset(bottomSafeArea: CGFloat) -> CGFloat {
        // On iOS 26 the floating 62 pt tab bar sits 21 pt above the home indicator edge.
        if #available(iOS 26, *) { return 62 + min(bottomSafeArea, 21) }
        return 49 + bottomSafeArea
    }

    @ViewBuilder
    private func navigationHeader<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        let surface = content()
        if #available(iOS 26, *), selection != .clipboard {
            surface
                .scrollEdgeEffectStyle(.soft, for: .top)
                .safeAreaBar(edge: .top, spacing: 0) { currentHeader }
        } else {
            surface.safeAreaInset(edge: .top, spacing: 0) { currentHeader }
        }
    }

    private var currentHeader: some View {
        let subtitle: LocalizedStringResource = switch selection {
        case .photos, .files: "Drag to a Portal"
        case .clipboard: "Drag to send. Pull to copy."
        }
        let releaseHint: LocalizedStringResource? = switch selection {
        case .photos, .files:
            fileDropReady || phoneDropReady ? "Release to send" : nil
        case .clipboard:
            if let drag = link.clipboardDrag, drag.releasedAt == nil, PortalAppearance.isInDropZone(at: drag.pull) {
                drag.direction == .toMac ? "Release to send" : "Release to copy"
            } else {
                nil
            }
        }
        return PortalTabHeader(title: selection.title, subtitle: subtitle, releaseHint: releaseHint)
            .background {
                if #unavailable(iOS 26) {
                    if selection != .clipboard { Rectangle().fill(.regularMaterial) }
                }
            }
            .transformEnvironment(\.colorScheme) { if let headerScheme { $0 = headerScheme } }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
                headerHeight = $0.height
                headerBottom = $0.maxY
            }
            .opacity(cubePresented ? 1 : navigationOpacity)
            .allowsHitTesting(!cubePresented && !hidesNavigation)
            .accessibilityHidden(cubePresented || hidesNavigation)
    }

    private var statusControl: some View {
        let canClose = pairingPresented && !phonePairingClosing && link.phoneTrial?.stage != .returned
        let hidden = !pairingPresented && hidesNavigation
        return MacConnectionBadge(link: link, phoneLink: phoneLink,
                                  openPairing: presentPairingCube, openPhonePairing: openPhonePairing,
                                  closePairing: canClose ? closePairing : nil)
            .transformEnvironment(\.colorScheme) { if let headerScheme { $0 = headerScheme } }
            .opacity(pairingPresented ? (canClose ? 1 : 0) : navigationOpacity)
            .disabled(phonePairingClosing)
            .allowsHitTesting(!hidden && (!pairingPresented || canClose))
            .accessibilityHidden(hidden || (pairingPresented && !canClose))
    }

    private var tabSelectionLocked: Bool {
        incomingPairingCube != nil || incomingPortalVisible || incomingPhonePortalVisible || link.remotePortalPull != nil ||
            phoneLink.remotePortalPull != nil || (link.isTransferring && !outgoing.isSending(through: link)) ||
            (phoneLink.isTransferring && !outgoing.isSending(through: phoneLink)) ||
            !fileArrivals.isEmpty || !photoArrivals.isEmpty || !queuedArrivals.isEmpty
    }

    private func selectTab(_ section: Section) {
        guard !tabSelectionLocked else { return }
        guard selection == section else {
            fileDropReady = false
            phoneDropReady = false
            selection = section
            return
        }
        switch section {
        case .photos:
            if !viewingPhoto { photosReselected = UUID() }
        case .files:
            filesReselected = UUID()
        case .clipboard:
            break
        }
    }

    private func showTransferSource(_ section: Section) -> Bool {
        guard !pairingPresented, !cameraPresented, !hidesNavigation else { return false }
        if selection == section { return true }
        guard !tabSelectionLocked else { return false }
        selectTab(section)
        return true
    }

    private func requestCamera() {
        guard hasPhotoAccess, !requestingCamera, !cameraPresented, selection == .photos, scenePhase != .background else { return }
        let authorization = AVCaptureDevice.authorizationStatus(for: .video)
        switch authorization {
        case .authorized, .notDetermined:
            guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
                cameraIssue = .unavailable
                return
            }
            if authorization == .authorized {
                cameraPresented = true
                return
            }
            requestingCamera = true
            Task {
                defer { requestingCamera = false }
                let allowed = await AVCaptureDevice.requestAccess(for: .video)
                guard PortalLink.hasPhonePhotoAccess else { return }
                if allowed {
                    cameraPresented = selection == .photos && scenePhase != .background
                } else {
                    cameraIssue = .permissionDenied
                }
            }
        case .denied:
            cameraIssue = .permissionDenied
        case .restricted:
            cameraIssue = .restricted
        @unknown default:
            cameraIssue = .unavailable
        }
    }

    private func photoCaptured() {
        guard hasPhotoAccess, let image = pendingCameraImage else { return }
        pendingCameraImage = nil
        selection = .photos
        capture = PortalCapture(id: UUID(), image: image)
    }

    private func presentPairingCube() {
        guard hasPhotoAccess, !pairingPresented, link.needsPairing || phoneLink.needsPairing else { return }
        cubePresented = true
    }

    private func warmPairingCubeDiscovery() {
        link.beginMacCubeDiscovery()
        phonePairing.warmNearbyDiscovery()
    }

    private func trackPairingCubePreview(_ side: PairingCubeSide?, _ pull: Double, _ pose: PortalFilePreview.Pose?) {
        if side != .mac || pose == nil { link.updateMacCubePreview(nil) }
        if side != .iphone || pose == nil { phonePairing.updateNearbyPreview(nil) }
        guard let side, let pose else { return }
        switch side {
        case .mac:
            link.updateMacCubePreview(pull, height: pose.y, fraction: pose.fraction)
        case .iphone:
            phonePairing.updateNearbyPreview(pull, height: pose.y, fraction: pose.fraction,
                                             width: pose.width, angle: pose.angle)
        }
    }

    @discardableResult
    private func connectWithCube(to side: PairingCubeSide, pose: PortalFilePreview.Pose, pull: Double,
                                 source: PairingCubeDragSource?) -> Bool {
        guard hasPhotoAccess, !phonePairingPresented, !cameraPresented, !outgoing.isActive else { return false }
        switch side {
        case .mac:
            guard link.needsPairing, link.prepareMacCubeTrial() else { return false }
            if pose.fraction > 0 {
                link.publishTrialMotion(PortalLink.trialIdlePull, position: (pose.y, pose.fraction))
            }
            guard link.sendPhoneTrial(height: pose.y) else { return false }
            cubePresented = true
        case .iphone:
            guard phoneLink.needsPairing else { return false }
            link.cancelMacCubeTrial()
            phonePairing.preparePresentation()
            guard phonePairing.beginNearbyPairing(at: pose.y, pose: pose, pull: pull),
                  let id = phonePairing.offeredID else { return false }
            if let source { parkedPairingCubeSource = (id, source) }
            cubePresented = false
            phonePairingMode = .sending
        }
        return true
    }

    private var automaticPhonePairingMode: PhonePeerCube.Mode? {
        pendingHeldPhonePreview != nil || pendingPhoneInvitation != nil ? .receiving : nil
    }

    private var pendingHeldPhonePreview: PhonePeerPairing.HeldPreview? {
        canPresentIncomingPhoneCube ? phonePairing.incomingPreview : nil
    }

    private var canPresentIncomingPhoneCube: Bool {
        let macStage = link.phoneTrial?.stage
        guard hasPhotoAccess, scenePhase != .background, phoneLink.needsPairing, !phonePairingPresented,
              macStage == nil || macStage == .ready,
              !cameraPresented, !requestingCamera, cameraIssue == nil,
              !tabSelectionLocked, !outgoing.isActive, outgoing.failure == nil,
              !fileDropReady, !phoneDropReady, !fileDragUsesFooter else { return false }
        return true
    }

    private var pendingPhoneInvitation: Data? {
        guard scenePhase == .active, canPresentIncomingPhoneCube else { return nil }
        return phonePairing.offers.first(where: { $0.expiresAt > .now })?.id
    }

    private func presentIncomingPhoneInvitation() {
        guard pendingPhoneInvitation != nil else { return }
        cubePresented = false
        link.cancelMacCubeTrial()
        phonePairing.preparePresentation()
        phonePairingMode = .receiving
    }

    private func openPhonePairing() {
        if phoneLink.needsPairing { presentPairingCube() }
    }

    private func closePairing() {
        if phonePairingPresented, !phonePairingClosing {
            phonePairingClosing = true
        } else if cubePresented {
            cubePresented = false
            link.cancelMacCubeTrial()
        }
    }

    private func dismissPhonePairing() {
        let source = parkedPairingCubeSource?.source
        parkedPairingCubeSource = nil
        phonePairing.showIncomingOffer(nil)
        phonePairingMode = nil
        phonePairingClosing = false
        source?.finish()
    }

    private func returnOutgoingPairingCube(_ id: Data, from center: CGPoint, width: CGFloat, angle: Double) -> Bool {
        guard let parkedPairingCubeSource, parkedPairingCubeSource.id == id else { return false }
        return parkedPairingCubeSource.source.returnToTile(center, width, angle)
    }

    private func landReturnedCube(_ trial: PortalLink.PhoneTrial, artwork: URL?, aspect: CGFloat) async {
        defer {
            if link.phoneTrial?.id == trial.id {
                link.finishPhoneTrial()
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { cubePresented = false }
            }
        }
        let cube = await savePairingCube(artwork)
        if case let .photos(assetID, _)? = cube { link.recordTrialAsset(assetID, for: trial.id) }
        guard !Task.isCancelled, link.phoneTrial?.id == trial.id else { return }
        guard let cube, let artwork else {
            if incomingPairingCube?.origin == .mac(trial.id) { incomingPairingCube = nil }
            return
        }
        let y = CGFloat(trial.returnEdgePose?.height ?? trial.returnHeight) / 255
        let fraction = CGFloat(trial.returnEdgePose?.fraction ?? 66) / 255
        let flight = incomingPairingCube?.origin == .mac(trial.id) ? incomingPairingCube?.flight : nil
        landPairingCube(cube, artwork: artwork, id: flight?.id ?? trial.id, edge: .left,
                        pose: .init(y: y, fraction: fraction, width: 215, aspect: aspect))
    }

    private var pairingCubeInArrivalQueue: Bool {
        guard let id = incomingPairingCube?.flight.id else { return false }
        return (photoArrivals + fileArrivals + queuedArrivals).contains { $0.preview.id == id }
    }

    private var galleryShowsIncomingPairingCube: Bool {
        guard let id = incomingPairingCube?.flight.id, selection == visibleSection else { return false }
        let arrivals = selection == .photos ? photoArrivals : fileArrivals
        return selection != .clipboard && arrivals.contains { $0.preview.id == id }
    }

    private func startMacCubeFlight(_ trial: PortalLink.PhoneTrial, at center: CGPoint, width: CGFloat, angle: Double,
                                    in bounds: CGRect) {
        guard incomingPairingCube?.origin != .mac(trial.id) else { return }
        startPairingCubeFlight(.mac(trial.id), at: center, width: width, angle: angle, in: bounds)
    }

    private func startPhoneCubeFlight(_ offerID: Data, at center: CGPoint, width: CGFloat, angle: Double, in bounds: CGRect) {
        startPairingCubeFlight(.phone(offerID), at: center, width: width, angle: angle, in: bounds)
    }

    private func startPairingCubeFlight(_ origin: IncomingPairingCube.Origin, at center: CGPoint, width: CGFloat,
                                        angle: Double, in bounds: CGRect) {
        guard let image = Self.cubeImage else { return }
        let parkingPosition = CGPoint(x: bounds.midX, y: bounds.maxY - min(180, bounds.height * 0.24))
        incomingPairingCube = IncomingPairingCube(origin: origin, flight: .init(
            releaseCenter: center, parkingCenter: parkingPosition, width: width, releaseAngle: angle,
            image: image, releasedAt: CACurrentMediaTime()))
        let access = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        selection = access == .denied || access == .restricted ? .files : .photos
    }

    private func abortPhoneCubeFlight(_ offerID: Data) -> (center: CGPoint, width: CGFloat, angle: Double)? {
        guard let incomingPairingCube, incomingPairingCube.origin == .phone(offerID) else { return nil }
        let pose = incomingPairingCube.flight.sample(at: CACurrentMediaTime(), reduceMotion: reduceMotion)
        self.incomingPairingCube = nil
        return (pose.center, pose.size.width, pose.angle)
    }

    private func landPhoneCube(_ receipt: PhonePeerPairing.CubeReceipt) async {
        let artwork = Self.cubeArtwork
        let cube = await savePairingCube(artwork)
        guard !Task.isCancelled, !receipt.outgoing else { return }
        guard let cube, let artwork else {
            _ = abortPhoneCubeFlight(receipt.id)
            return
        }
        let flight = incomingPairingCube?.origin == .phone(receipt.id) ? incomingPairingCube?.flight : nil
        landPairingCube(cube, artwork: artwork, id: flight?.id ?? UUID(), edge: .right,
                        pose: receipt.releasePose ?? .init(y: receipt.height, fraction: 0.40, width: 215,
                                                           aspect: 1344.0 / 1170))
    }

    private static let cubeArtwork = Bundle.main.url(forResource: "Portal Cube", withExtension: "png")
    private static let cubeImage = cubeArtwork.flatMap { UIImage(contentsOfFile: $0.path) }

    private enum SavedPairingCube {
        case photos(String, reused: Bool)
        case files(URL)
    }

    private struct PairingCubeFile: Codable, Equatable {
        let name: String
        let fileNumber: UInt64

        init?(at url: URL) {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let fileNumber = attributes[.systemFileNumber] as? NSNumber else { return nil }
            self.name = url.lastPathComponent
            self.fileNumber = fileNumber.uint64Value
        }

        var url: URL { URL.documentsDirectory.appending(path: name) }
    }

    private func isPairingCube(_ id: PortalFileEntry.ID) -> Bool {
        guard case let .document(url) = id,
              let stored = try? JSONDecoder().decode(PairingCubeFile.self, from: pairingCubeFile),
              stored.name == url.lastPathComponent,
              PairingCubeFile(at: url) == stored else { return false }
        return !pairingPhotoIsVisible
    }

    private var pairingPhotoIsVisible: Bool {
        let access = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        return !pairingCubeAssetID.isEmpty && (access == .authorized || access == .limited) &&
            PHAsset.fetchAssets(withLocalIdentifiers: [pairingCubeAssetID], options: nil).firstObject != nil
    }

    private func savePairingCube(_ artwork: URL?) async -> SavedPairingCube? {
        guard PortalLink.hasPhonePhotoAccess, !Task.isCancelled else { return nil }
        if pairingPhotoIsVisible {
            pendingPairingCubeSave = false
            return .photos(pairingCubeAssetID, reused: true)
        }
        // Full access lets us distinguish a deleted photo from one hidden by Limited access.
        if PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized { pairingCubeAssetID = "" }
        if let stored = try? JSONDecoder().decode(PairingCubeFile.self, from: pairingCubeFile),
           PairingCubeFile(at: stored.url) == stored {
            pendingPairingCubeSave = false
            return .files(stored.url)
        }
        if let cubeImport { return try? await cubeImport.value }
        let task = Task<SavedPairingCube, Error> {
            guard let artwork else { throw PortalPhotos.ImportError.unsupportedFormat }
            let access = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            guard PortalLink.allowsPhonePhotoAccess(access) else { throw CancellationError() }
            if pairingCubeAssetID.isEmpty,
               let assetID = try? await PortalPhotos.importTrialCube(at: artwork) {
                // Keep the identity even if the Limited library has no visible slot for the new asset.
                pairingCubeAssetID = assetID
                if access == .authorized { return .photos(assetID, reused: false) }
                for delay in [0, 65, 150] {
                    if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
                    if pairingPhotoIsVisible { return .photos(assetID, reused: false) }
                }
            }
            try Task.checkCancellation()
            guard PortalLink.hasPhonePhotoAccess else { throw CancellationError() }
            let staged = URL.temporaryDirectory.appending(path: UUID().uuidString).appendingPathExtension("png")
            try FileManager.default.copyItem(at: artwork, to: staged)
            defer { try? FileManager.default.removeItem(at: staged) }
            let url = try await PortalFileLibrary.shared.publishIncoming(staged, named: artwork.lastPathComponent)
            return .files(url)
        }
        cubeImport = task
        defer { cubeImport = nil }
        do {
            let cube = try await task.value
            guard PortalLink.hasPhonePhotoAccess else { return nil }
            switch cube {
            case let .photos(assetID, _): pairingCubeAssetID = assetID
            case let .files(url):
                if let stored = PairingCubeFile(at: url), let data = try? JSONEncoder().encode(stored) {
                    pairingCubeFile = data
                }
                fileNotice = FileNotice(text: String(localized: "Portal Cube saved to Files"), symbol: "folder")
            }
            pendingPairingCubeSave = false
            return cube
        } catch {
            guard !Task.isCancelled, PortalLink.hasPhonePhotoAccess else { return nil }
            fileNotice = FileNotice(text: String(localized: "Couldn’t save Portal Cube"), symbol: "exclamationmark.circle.fill")
            return nil
        }
    }

    private func landPairingCube(_ cube: SavedPairingCube, artwork: URL, id: UUID, edge: PortalFilePreview.Edge,
                                 pose: PortalFilePreview.Pose) {
        let preview = PortalFilePreview(id: id, pose: pose, image: nil, releasedAt: nil)
        let startsAt = CACurrentMediaTime()
        switch cube {
        case let .photos(assetID, reused):
            receiveArrivals([.init(preview: preview, destination: .photos, assetID: assetID, fileURL: nil,
                                   stackIndex: 0, startsAt: startsAt, localArtworkURL: artwork, edge: edge,
                                   revealsPhotoInGrid: !reused)])
            AccessibilityNotification.Announcement("Portal Cube saved to Photos").post()
        case let .files(url):
            receiveArrivals([.init(preview: preview, destination: .files, assetID: nil, fileURL: url,
                                   stackIndex: 0, startsAt: startsAt, localArtworkURL: artwork, edge: edge)])
            AccessibilityNotification.Announcement("Portal Cube saved to Files").post()
        }
    }

    private var transferStatus: some View {
        Text(outgoing.sendsToPhone
             ? (outgoing.phase == .waiting ? "Waiting for iPhone" : "Sending to iPhone")
             : (outgoing.phase == .waiting ? "Waiting for Mac" : "Sending to Mac"))
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .background(.regularMaterial, in: Capsule())
            .portalCancellationCard(action: { outgoing.cancel() })
    }

    private var showsTransferPreview: Bool {
        (selection == .photos || selection == .files) && !outgoing.previews.isEmpty
    }

    private func refreshIdleTimer(phase: ScenePhase) {
        let waitingForCube = link.phoneTrial.map { $0.stage != .ready } ?? false
        UIApplication.shared.isIdleTimerDisabled = hasPhotoAccess && phase != .background &&
            (link.isTransferring || phoneLink.isTransferring || waitingForCube || phonePairingPresented)
    }

    private func beginIncomingDrag(_ destination: PortalLink.FileReception.Destination) {
        // A new Mac drag takes over any outstanding landing presentation.
        if fileArrivals.isEmpty && photoArrivals.isEmpty { selectIncomingTab(destination) }
    }

    private func selectIncomingTab(_ destination: PortalLink.FileReception.Destination) {
        let section: Section = destination == .files ? .files : .photos
        incomingSection = section
        guard selection != section else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { selection = section }
    }

    private func incomingVisibilityChanged(_ visible: Bool) {
        incomingPortalVisible = visible
    }

    private func receiveArrivals(_ batch: [PortalLink.PreviewArrival]) {
        guard hasPhotoAccess, !batch.isEmpty else { return }
        // Preserve the Files-first presentation of a legacy combined receipt.
        queuedArrivals += batch.filter { $0.destination == .files } + batch.filter { $0.destination == .photos }
        presentQueuedArrivals()
    }

    private func presentQueuedArrivals() {
        guard let next = queuedArrivals.first?.destination,
              fileArrivals.isEmpty || next == .files,
              photoArrivals.isEmpty || next == .photos else { return }
        let group = queuedArrivals.prefix { $0.destination == next }
        if next == .files { fileArrivals += group }
        else { photoArrivals += group }
        queuedArrivals.removeFirst(group.count)
        selectIncomingTab(next)
    }

    private func showPhotoFallbackNotice(_ notice: (name: String, permissionDenied: Bool)) {
        let text: String = notice.permissionDenied ? "Saved to Files. Allow Photos access in Settings."
            : "Photos couldn’t import this item. Saved to Files."
        let announcement: String = "\(text) \(notice.name)"
        fileNotice = FileNotice(text: text, symbol: "folder")
        AccessibilityNotification.Announcement(announcement).post()
    }

    private func showFileNotice(for event: PortalLink.FileReception) {
        switch event {
        case let .saved(name, destination, _, _, final):
            let text = destination == .files ? "Saved to Files" : "Saved to Photos"
            if final { AccessibilityNotification.Announcement("\(text). \(name)").post() }
        case let .photoSaveFailed(name, permissionDenied):
            let text = permissionDenied ? "Allow Portal to add photos in Settings" : "Couldn’t save to Photos"
            fileNotice = FileNotice(text: text, symbol: "exclamationmark.circle.fill")
            AccessibilityNotification.Announcement("\(text). \(name)").post()
        case .started, .interrupted:
            break
        }
    }

    private struct FileNotice: Identifiable {
        let id = UUID()
        let text: String
        let symbol: String
    }

    private enum CameraIssue {
        case unavailable, permissionDenied, restricted

        var message: LocalizedStringResource {
            switch self {
            case .unavailable: "Camera capture is unavailable on this device."
            case .permissionDenied: "Allow Portal to use the camera in Settings."
            case .restricted: "Camera access is restricted on this device."
            }
        }
    }
}

private extension View {
    @ViewBuilder func portalStatusBarAppearance(_ scheme: ColorScheme?) -> some View {
        if #available(iOS 27, *) {
            toolbarColorScheme(scheme, for: .statusBar)
        } else {
            self
        }
    }
}

private struct PortalTabBarFade: UIViewControllerRepresentable {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let opacity: Double
    let duration: TimeInterval
    let hiddenForBurn: Bool
    let interactive: Bool
    let interfaceStyle: UIUserInterfaceStyle

    private var targetOpacity: Double { hiddenForBurn ? 0 : opacity }
    private var burnOffset: CGFloat { hiddenForBurn && !reduceMotion ? PortalBurnFooter.travel : 0 }

    func makeUIViewController(context: Context) -> Controller {
        let controller = Controller()
        controller.opacity = targetOpacity
        controller.hiddenForBurn = hiddenForBurn
        controller.burnOffset = burnOffset
        controller.interactive = interactive
        controller.interfaceStyle = interfaceStyle
        return controller
    }

    func updateUIViewController(_ controller: Controller, context: Context) {
        let burnChanged = controller.hiddenForBurn != hiddenForBurn || controller.burnOffset != burnOffset
        controller.opacity = targetOpacity
        controller.hiddenForBurn = hiddenForBurn
        controller.burnOffset = burnOffset
        controller.interactive = interactive
        controller.interfaceStyle = interfaceStyle
        guard let bar = controller.tabBarController?.tabBar else { return }
        controller.updateAppearanceAndInteraction(bar)
        if burnChanged {
            UIView.animate(withDuration: PortalBurnFooter.duration, delay: 0,
                           options: [.curveEaseInOut, .beginFromCurrentState]) {
                bar.alpha = targetOpacity
                bar.transform = CGAffineTransform(translationX: 0, y: burnOffset)
            }
            return
        }
        guard bar.alpha != targetOpacity else { return }
        let changes = { bar.alpha = targetOpacity }
        if duration == 0 {
            UIView.performWithoutAnimation(changes)
        } else if #available(iOS 18, *) {
            context.animate(changes: changes)
        } else {
            UIView.animate(withDuration: duration, delay: 0,
                           options: [.curveEaseInOut, .beginFromCurrentState], animations: changes)
        }
    }

    final class Controller: UIViewController {
        var opacity = 1.0
        var hiddenForBurn = false
        var burnOffset: CGFloat = 0
        var interactive = true
        var interfaceStyle: UIUserInterfaceStyle = .unspecified

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            guard let bar = tabBarController?.tabBar else { return }
            updateAppearanceAndInteraction(bar)
            if bar.alpha != opacity { bar.alpha = opacity }
            if burnOffset != 0 { bar.transform = CGAffineTransform(translationX: 0, y: burnOffset) }
        }

        func updateAppearanceAndInteraction(_ bar: UITabBar) {
            if bar.overrideUserInterfaceStyle != interfaceStyle {
                bar.overrideUserInterfaceStyle = interfaceStyle
            }
            bar.isUserInteractionEnabled = interactive
            bar.accessibilityElementsHidden = !interactive
        }
    }
}

private enum PortalStatusControlAnchor: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        if let next = nextValue() { value = next }
    }
}

private struct PortalTabHeader: View {
    @ScaledMetric(relativeTo: .largeTitle) private var titleSize = 44.0
    let title: LocalizedStringResource
    let subtitle: LocalizedStringResource
    let releaseHint: LocalizedStringResource?

    private var spacedTitle: AttributedString {
        // Preserve the negative tracking between letters while leaving room for the final glyph.
        AttributedString(localized: title) + AttributedString("\u{202F}")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(spacedTitle)
                    // The system font's width setting 0.5 selects SF Pro's wdth axis at 150.
                    .font(.system(size: titleSize, weight: .semibold).width(.init(0.5)))
                    .tracking(-1.8)
                    .lineLimit(1)
                    .minimumScaleFactor(0.60)
                    .accessibilityLabel(Text(title))
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                Color.clear
                    .frame(width: MacConnectionBadge.diameter, height: MacConnectionBadge.diameter)
                    .anchorPreference(key: PortalStatusControlAnchor.self, value: .bounds) { $0 }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .zIndex(1)
            Text(subtitle)
                .tracking(-0.5)
                .opacity(releaseHint == nil ? 1 : 0)
                .accessibilityHidden(releaseHint != nil)
                .overlay(alignment: .topLeading) {
                    if let releaseHint { Text(releaseHint).tracking(-0.5) }
                }
                .font(.subheadline.weight(.semibold))
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .padding(.bottom, 32)
        .foregroundStyle(.primary)
    }

}


enum PairingCubeSide: Equatable {
    case mac, iphone

    var rightward: Bool { self == .iphone }
}

struct PairingCubeDragSource {
    let returnToTile: (CGPoint, CGFloat, Double) -> Bool
    let finish: () -> Void
}

private struct PortalPairingCube: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var translation = CGSize.zero
    @State private var holdOrigin: CGPoint?
    @State private var heldSince: TimeInterval?
    @State private var heldHover = Hover.zero
    @State private var floatStarts = TimeInterval.infinity
    @State private var cubeArrived = false
    @State private var arrowReady = false
    @State private var portalDrag: PortalDrag?
    @State private var departure: Departure?
    @State private var fallDuration: TimeInterval?
    @State private var downwardTravel: CGFloat = 0
    @State private var fallOffset: CGFloat = 0
    @ObservedObject var link: PortalLink
    @ObservedObject var phoneLink: PortalLink
    let macPortal: PortalControls
    let phonePortal: PortalControls
    let effects: PortalEffects
    let phoneEffects: PortalEffects
    let connect: (PairingCubeSide, PortalFilePreview.Pose, Double) -> Bool
    let warmDiscovery: () -> Void
    let trackPreview: (PairingCubeSide?, Double, PortalFilePreview.Pose?) -> Void
    let dismiss: () -> Void
    let macCubeInFlight: Bool
    let startMacFlight: (PortalLink.PhoneTrial, CGPoint, CGFloat, Double, CGRect) -> Void
    let landReturnedCube: (PortalLink.PhoneTrial, URL?, CGFloat) async -> Void

    private struct Hover {
        var offset: CGSize
        var angle: Double

        static let zero = Hover(offset: .zero, angle: 0)
    }

    private struct Departure {
        let position: CGPoint
        let startedAt: TimeInterval
    }

    private struct CuePlacement {
        let anchor: CGPoint
        let length: CGFloat
    }

    private struct PortalDrag {
        let side: PairingCubeSide
        let startX: CGFloat
    }

    private static let url = Bundle.main.url(forResource: "Portal Cube", withExtension: "png")
    private static let artwork = url.flatMap { UIImage(contentsOfFile: $0.path) }
    private static let aspect = artwork.map { $0.size.width / $0.size.height } ?? (1344 / 1170)
    private static let entryDuration = 0.71
    private let heldScale: CGFloat = 1.12
    private static let heldThrowDistance: CGFloat = 110
    private static let cueRetractionFraction: CGFloat = 0.70
    private static let oppositeCueRetractionFraction: CGFloat = 0.50
    private static let fallAcceleration: CGFloat = 3_200

    private var throwingDown: Bool { fallDuration != nil }
    private var dragging: Bool { holdOrigin != nil }
    private var canConnect: Bool { Self.artwork != nil && (link.needsPairing || phoneLink.needsPairing) }
    private var settle: Animation? { reduceMotion ? nil : .spring(response: 0.33, dampingFraction: 0.84) }

    var body: some View {
        GeometryReader { geometry in
            let bounds = geometry.frame(in: .global)
            let width = min(215, bounds.width * 0.51)
            let stage = link.phoneTrial?.stage
            ZStack {
                Color.black.opacity(cubeArrived ? 0.62 : 0)
                    .animation(reduceMotion ? nil : .easeOut(duration: Self.entryDuration), value: cubeArrived)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                effects.environment(\.portalTabActive, true)
                phoneEffects.environment(\.portalTabActive, true)
                Color.clear.contentShape(Rectangle()).accessibilityHidden(true)
                switch stage {
                case .ready, nil:
                    TimelineView(.animation(minimumInterval: 1.0 / 60, paused: reduceMotion || throwingDown)) { _ in
                        let motion = if !reduceMotion, let heldSince {
                            PortalHeldMotion.sample(since: heldSince)
                        } else { PortalHeldMotion.zero }
                        ZStack {
                            if arrowReady && canConnect {
                                if link.needsPairing { cue(toward: .mac, in: bounds, width: width, motion: motion) }
                                if phoneLink.needsPairing { cue(toward: .iphone, in: bounds, width: width, motion: motion) }
                            }
                            suspendedCube(in: bounds, width: width, motion: motion)
                        }
                    }
                    .offset(y: fallOffset)
                    if let issue = link.macCubeIssue, !dragging {
                        message(Text(issue)).offset(y: width / 2 + 32)
                    }
                case .onMac where link.trialEdgePose != nil || link.phoneTrial?.returnEdgePose != nil,
                     .returned:
                    if !macCubeInFlight, let trial = link.phoneTrial {
                        let pose = trial.returnEdgePose ?? link.trialEdgePose
                        let entry = pose?.center(in: bounds.size, width: width, at: .left)
                            ?? CGPoint(x: -width / 2, y: bounds.height * CGFloat(trial.returnHeight) / 255)
                        card(width: width)
                            .rotationEffect(.degrees(reduceMotion ? 0 : -8))
                            .position(entry)
                            .animation(reduceMotion ? nil : .easeOut(duration: 0.075), value: pose)
                            .accessibilityHidden(true)
                    }
                case .sending, .onMac:
                    if !reduceMotion, let departure, CACurrentMediaTime() - departure.startedAt < 0.22 {
                        TimelineView(.animation) { _ in
                            let elapsed = CACurrentMediaTime() - departure.startedAt
                            if elapsed < 0.22 {
                                let t = CGFloat(elapsed / 0.22)
                                card(width: width * heldScale * (1 - 0.08 * t))
                                    .rotationEffect(.degrees(Double(PortalFilePreview.heldAngle)))
                                    .position(x: departure.position.x + (-width - departure.position.x) * t * t,
                                              y: departure.position.y)
                                    .accessibilityHidden(true)
                            } else {
                                macProgress
                            }
                        }
                    } else {
                        macProgress
                    }
                }
            }
            .onChange(of: link.phoneTrial, initial: true) { _, trial in
                if let trial, trial.stage == .returned || (trial.stage == .onMac && trial.returnEdgePose != nil) {
                    flyMacCube(trial, in: bounds, width: width)
                }
            }
            .task(id: link.phoneTrial?.stage == .returned ? link.phoneTrial?.id : nil) {
                guard let trial = link.phoneTrial, trial.stage == .returned else { return }
                flyMacCube(trial, in: bounds, width: width)
                await landReturnedCube(trial, Self.url, Self.aspect)
            }
        }
        .task {
            if reduceMotion {
                cubeArrived = true
                arrowReady = true
                return
            }
            do {
                try await Task.sleep(for: .milliseconds(90))
                withAnimation(.spring(response: Self.entryDuration, dampingFraction: 0.60)) { cubeArrived = true }
                floatStarts = CACurrentMediaTime() + 0.62
                try await Task.sleep(for: .milliseconds(300))
                arrowReady = true
            } catch { return }
        }
        .task(id: fallDuration) {
            guard let fallDuration, !reduceMotion else { return }
            do {
                try await Task.sleep(for: .seconds(fallDuration))
                dismiss()
            } catch {}
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .background else { return }
            if throwingDown { dismiss() }
            else if dragging || downwardTravel > 0 { resetDrag() }
        }
        .onDisappear {
            if dragging && !throwingDown { resetDrag() }
        }
    }

    private func flyMacCube(_ trial: PortalLink.PhoneTrial, in bounds: CGRect, width: CGFloat) {
        let pose = trial.returnEdgePose?.center(in: bounds.size, width: width, at: .left)
            ?? CGPoint(x: -width / 2, y: bounds.height * CGFloat(trial.returnHeight) / 255)
        let center = CGPoint(x: bounds.minX + pose.x, y: bounds.minY + pose.y)
        startMacFlight(trial, center, width, reduceMotion ? 0 : -8, bounds)
    }

    private func restingCenter(in bounds: CGRect, hover: Hover) -> CGPoint {
        CGPoint(x: bounds.midX + hover.offset.width, y: bounds.midY + hover.offset.height)
    }

    private func cuePlacement(toward side: PairingCubeSide, in bounds: CGRect, width: CGFloat,
                              hover: Hover) -> CuePlacement {
        let center = restingCenter(in: CGRect(origin: .zero, size: bounds.size), hover: hover)
        let anchor = TrialPortalCue.origin(nearCubeAt: center, size: CGSize(width: width, height: width / Self.aspect),
                                           rightward: side.rightward, angle: hover.angle, below: side.rightward)
        let available = (side.rightward ? bounds.width - anchor.x : anchor.x) - 14
        let tuck = side.rightward ? width * 0.12 : 0
        return CuePlacement(anchor: CGPoint(x: anchor.x - tuck, y: anchor.y),
                            length: min(width * 0.82, available))
    }

    @ViewBuilder
    private func cue(toward side: PairingCubeSide, in bounds: CGRect, width: CGFloat, motion: PortalHeldMotion) -> some View {
        let hover = dragging ? heldHover : hovering()
        let direction: CGFloat = side.rightward ? 1 : -1
        let horizontalTravel = holdOrigin.map {
            (restingCenter(in: bounds, hover: hover).x + translation.width - $0.x) * direction
        } ?? 0
        let isDeparting = downwardTravel == 0 && horizontalTravel > 0
        let placement = cuePlacement(toward: side, in: bounds, width: width, hover: hover)
        if placement.length >= 40 {
            let cueMotion: TrialPortalHint.DragMotion? = if downwardTravel > 0 {
                .intoCube(downwardRetractionProgress(in: bounds))
            } else if isDeparting {
                .towardPortal(displacement: horizontalTravel)
            } else if let portalDrag {
                .intoCube(oppositeCueProgress(for: portalDrag, in: bounds))
            } else {
                nil
            }
            let offset = CGSize(width: translation.width + motion.offset.width, height: translation.height + motion.offset.height)
            let origin = CGPoint(x: placement.anchor.x + offset.width, y: placement.anchor.y + offset.height)
            let cubeMidX = bounds.width / 2 + hover.offset.width + offset.width
            let cubeMidY = bounds.height / 2 + hover.offset.height + offset.height
            let cubeHeight = width / Self.aspect * (dragging ? heldScale : 1)
            let hiddenTop = side.rightward && !isDeparting ? cubeMidY - cubeHeight * 0.33 : 0
            let overlap = width * 0.10
            let visibleWidth: CGFloat = if isDeparting {
                bounds.width
            } else {
                side.rightward ? bounds.width - cubeMidX + overlap : cubeMidX + overlap
            }
            TrialPortalHint(origin: origin, length: placement.length, rightward: side.rightward,
                            lines: [String(localized: "Hold and drag me"),
                                    side.rightward ? String(localized: "to open iPhone Portal")
                                                   : String(localized: "to open Mac Portal")],
                            exiting: false, usesPink: true, dropsThenTurns: side.rightward, slidesUnderCube: true,
                            dragMotion: cueMotion)
                .mask(alignment: side.rightward ? .bottomTrailing : .bottomLeading) {
                    Rectangle().frame(width: min(bounds.width, max(0, visibleWidth)),
                                      height: min(bounds.height, max(0, bounds.height - hiddenTop)))
                }
        }
    }

    private func oppositeCueProgress(for portalDrag: PortalDrag, in bounds: CGRect) -> CGFloat {
        let currentX = restingCenter(in: bounds, hover: heldHover).x + translation.width
        let boundary = controls(for: portalDrag.side).sideDropBoundaryX
        let direction: CGFloat = portalDrag.side.rightward ? 1 : -1
        let target = bounds.midX + (boundary - bounds.midX) * Self.oppositeCueRetractionFraction
        let toTarget = (target - portalDrag.startX) * direction
        let towardPortal = (currentX - portalDrag.startX) * direction
        return min(1, max(0, towardPortal / max(1, toTarget)))
    }

    private func downwardRetractionProgress(in bounds: CGRect) -> CGFloat {
        let startY = holdOrigin?.y ?? bounds.midY
        let distance = max(1, (bounds.maxY - startY) * Self.cueRetractionFraction)
        // Let the animation pass one so the cue hides at the threshold during the fall.
        return downwardTravel / distance
    }

    private func suspendedCube(in bounds: CGRect, width: CGFloat, motion: PortalHeldMotion) -> some View {
        let localBounds = CGRect(origin: .zero, size: bounds.size)
        let hover = dragging ? heldHover : hovering()
        let center = restingCenter(in: localBounds, hover: hover)
        let entryOffset = cubeArrived ? 0 : -center.y - width / Self.aspect
        let entryAngle: Double = cubeArrived ? 0 : 26
        let angle = entryAngle + (dragging && !reduceMotion ? PortalFilePreview.heldAngle : hover.angle)
            + motion.angle.degrees

        return card(width: width)
            .overlay {
                PhotoTouches(
                    dismiss: { handleDownwardSwipe($0, in: bounds, width: width) },
                    canHold: { _ in cubeArrived && canConnect && !throwingDown }
                ) { event in
                    handleHold(event, in: bounds, heldWidth: width * heldScale)
                }
            }
            .scaleEffect(dragging ? heldScale : 1)
            .rotationEffect(.degrees(angle))
            .position(x: center.x + translation.width + motion.offset.width,
                      y: center.y + entryOffset + translation.height + motion.offset.height)
            .accessibilityElement()
            .allowsHitTesting(!throwingDown)
            .accessibilityHidden(throwingDown)
            .accessibilityLabel("Portal Cube")
            .accessibilityActions {
                Button("Close portal setup", action: dismiss)
                let pose = PortalFilePreview.Pose(y: 0.5, fraction: 0.5, width: width, aspect: Self.aspect)
                if link.needsPairing { Button("Connect Mac") { _ = connect(.mac, pose, 0.84) } }
                if phoneLink.needsPairing { Button("Connect iPhone") { _ = connect(.iphone, pose, 0.84) } }
            }
    }

    @ViewBuilder private var macProgress: some View {
        if !link.macCubeTargets.isEmpty {
            VStack(spacing: 12) {
                Text("Choose a Mac").font(.headline).accessibilityAddTraits(.isHeader)
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(link.macCubeTargets) { target in
                            Button { link.selectMacCubeTarget(target.id) } label: {
                                Text(target.name).frame(maxWidth: .infinity, minHeight: 44)
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                    .padding(.horizontal, 2)
                }
                .frame(maxHeight: 240)
            }
            .padding(16)
            .frame(maxWidth: 280)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22))
        } else {
            message(link.phoneTrial?.stage == .onMac
                    ? Text("Send the cube back from your Mac") : Text("Looking for nearby Macs…"))
        }
    }

    private func message(_ text: Text) -> some View {
        text.font(.title3.weight(.semibold))
            .foregroundStyle(TrialPortalCue.pink)
            .allowedDynamicRange(.high)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 28)
    }

    private func hovering() -> Hover {
        guard !reduceMotion else { return .zero }
        let elapsed = max(0, CACurrentMediaTime() - floatStarts)
        return Hover(offset: CGSize(width: 4 * sin(elapsed * 1.25), height: 11 * sin(elapsed * 1.9)),
                     angle: 3.2 * sin(elapsed * 1.55))
    }

    private func card(width: CGFloat) -> some View {
        Group {
            if let artwork = Self.artwork {
                Image(uiImage: artwork).resizable().allowedDynamicRange(.high).scaledToFit()
            }
        }
        .frame(width: width, height: width / Self.aspect)
        .shadow(color: .black.opacity(dragging ? 0.37 : 0.21), radius: dragging ? 20 : 13, y: 10)
        .contentShape(Rectangle())
    }

    private func controls(for side: PairingCubeSide) -> PortalControls {
        side.rightward ? phonePortal : macPortal
    }

    private func handleDownwardSwipe(_ event: PhotoGestureEvent, in bounds: CGRect, width: CGFloat) {
        guard cubeArrived, !dragging, !throwingDown else { return }
        let distance = event.translation.height
        switch event.state {
        case .began, .changed:
            translation.height = max(0, distance)
            downwardTravel = translation.height
        case .ended where distance > abs(event.translation.width) &&
            (distance >= 65 || (distance >= 30 && event.velocity.y >= 700)):
            translation.height = distance
            downwardTravel = distance
            throwDown(in: bounds, width: width, velocity: event.velocity.y)
        case .ended, .cancelled, .failed:
            resetDrag()
        default:
            break
        }
    }

    private func throwDown(in bounds: CGRect, width: CGFloat, velocity: CGFloat) {
        trackPreview(nil, 0, nil)
        if reduceMotion {
            fallDuration = 0
            dismiss()
            return
        }

        let distance = max(width, bounds.height / 2 + width - translation.height)
        let speed = max(0, velocity)
        let acceleration = Self.fallAcceleration
        let duration = 2 * distance / (sqrt(speed * speed + 2 * acceleration * distance) + speed)
        let initialSlope = speed * duration / distance
        fallDuration = duration
        // With linear time, these control points give the quadratic displacement of a constant acceleration.
        withAnimation(.timingCurve(1 / 3, initialSlope / 3, 2 / 3, (1 + initialSlope) / 3, duration: duration)) {
            fallOffset = distance
            downwardTravel += distance
        }
    }

    private func handleHold(_ event: PhotoGestureEvent, in bounds: CGRect, heldWidth: CGFloat) {
        guard !throwingDown else { return }
        switch event.state {
        case .began:
            let hover = hovering()
            let center = restingCenter(in: bounds, hover: hover)
            withAnimation(settle) {
                heldHover = hover
                holdOrigin = event.location
                heldSince = CACurrentMediaTime()
                translation = CGSize(width: event.location.x - center.x, height: event.location.y - center.y)
            }
            warmDiscovery()
            macPortal.trialLiftFeedback()
        case .changed, .ended:
            guard let holdOrigin else { return }
            let movement = event.location.x - holdOrigin.x
            let downward = event.location.y - holdOrigin.y
            let movingDown = downward >= 12 && downward > abs(movement)
            let currentSide = portalDrag?.side
            let side: PairingCubeSide? = if let currentSide, (currentSide.rightward ? movement : -movement) >= 8 {
                currentSide
            } else if movingDown { nil }
            else if movement <= -12 && link.needsPairing { .mac }
            else if movement >= 12 && phoneLink.needsPairing { .iphone } else { nil }
            downwardTravel = side == nil && downward > abs(movement) ? downward : 0
            let center = restingCenter(in: bounds, hover: heldHover)
            if currentSide != side {
                if let currentSide {
                    let portal = controls(for: currentSide)
                    portal.endFileHold()
                    portal.cancel()
                }
                portalDrag = side.map { PortalDrag(side: $0, startX: center.x + translation.width) }
            }
            translation = CGSize(width: event.location.x - center.x, height: event.location.y - center.y)
            guard let side else {
                if event.state == .ended {
                    if movingDown && downward >= Self.heldThrowDistance {
                        throwDown(in: bounds, width: heldWidth, velocity: event.velocity.y)
                    } else {
                        resetDrag()
                    }
                } else {
                    trackPreview(nil, 0, nil)
                }
                return
            }
            let portal = controls(for: side)
            let held = event.state == .changed
            if !held, abs(movement) < 24 || portal.isOutsideFileDropZone(event.location.x) {
                resetDrag()
                return
            }
            let drag = portal.trackSideDrag(at: event.location, from: holdOrigin, held: held)
            let motion = if !reduceMotion, let heldSince { PortalHeldMotion.sample(since: heldSince) }
                else { PortalHeldMotion.zero }
            let heldCenter = CGPoint(x: event.location.x + motion.offset.width, y: event.location.y + motion.offset.height)
            let angle = reduceMotion ? 0 : PortalFilePreview.heldAngle + motion.angle.degrees
            let pose = PortalFilePreview.Pose(center: heldCenter, in: bounds, width: heldWidth, aspect: Self.aspect,
                                              edge: side.rightward ? .right : .left, angle: angle)
            if held {
                trackPreview(side, drag.pull, drag.pull > 0 ? pose : nil)
            } else {
                let connected = drag.ready && connect(side, pose, drag.pull)
                if connected && side == .mac {
                    departure = Departure(position: CGPoint(x: event.location.x - bounds.minX,
                                                            y: event.location.y - bounds.minY),
                                          startedAt: CACurrentMediaTime())
                }
                resetDrag(completed: connected)
            }
        case .cancelled, .failed:
            if dragging { resetDrag() }
        default:
            break
        }
    }

    private func resetDrag(completed: Bool = false) {
        if let portalDrag {
            let portal = controls(for: portalDrag.side)
            portal.endFileHold()
            portal.cancel()
            portal.endInvitationDrag(completed)
        }
        if !completed { trackPreview(nil, 0, nil) }
        floatStarts = CACurrentMediaTime() + 0.32
        withAnimation(settle) {
            portalDrag = nil
            holdOrigin = nil
            heldSince = nil
            translation = .zero
            downwardTravel = 0
        }
    }
}
