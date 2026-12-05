import AVFoundation
import AVKit
import SwiftUI
import UIKit

// FILE GUIDE: The main camera composition. It positions preview, overlays,
// thumb controls, dock, Settings and Gallery, then translates gestures into
// CameraController commands. It owns presentation state, not AVFoundation.

struct CameraScreen: View {
    private enum MonitoringRevealTarget: Equatable {
        case storage, scope, audio
    }

    @EnvironmentObject private var camera: CameraController
    @EnvironmentObject private var colors: CameraColorStore
    @EnvironmentObject private var shortcuts: ShortcutStore
    @EnvironmentObject private var preferences: CameraScreenPreferences
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var orientation = CameraOrientation.shared
    @AppStorage("incam.controls.layout") private var controlLayout = CameraControlLayout.floating
    @AppStorage("incam.capture.photoEnabled") private var photoEnabled = false
    // Composition assistance is always present. It is no longer a selectable
    // tool or a Settings option: the standard thirds guide and level aid are
    // available whenever the camera opens.
    @State private var levelEnabled = true
    @AppStorage("incam.monitor.scope.mode") private var savedSceneScopeMode = SceneScopeMode.off.rawValue

    @State private var grid = GridMode.thirds
    @State private var gridDensity = 3
    @State private var expandedDock: DockItem?
    @State private var controlPage = CameraControlPage.whiteBalance
    @State private var showSettings = false
    @State private var audioInspectorOpen = false
    @State private var showFormatChoices = false
    @State private var storageCollapsed = false
    @State private var audioCollapsed = false
    /// A tucked monitor recalls from a transient black circle at the left
    /// bezel; it is not a permanent side tab or a second widget.
    @State private var monitoringBulgeAmount: CGFloat = 0
    @State private var monitoringBulgeY: CGFloat = 0
    @State private var monitoringRevealTarget: MonitoringRevealTarget?
    @State private var monitoringRawRevealProgress: CGFloat = 0
    @State private var floatingMonitoringBallLocation: CGPoint?
    @State private var monitoringBallHoldScale: CGFloat = 1
    @State private var monitoringBallDragScale: CGFloat = 1
    @State private var monitoringBallHoldToken = UUID()
    /// Every hidden monitor follows the same physical right-pull as the
    /// black edge, so recall visibly unfolds its original compact rectangle.
    @State private var monitoringRevealProgress: CGFloat = 0
    @State private var monitoringRevealInProgress = false
    @State private var showScopeChoices = false
    /// The monitor may momentarily grow, without changing its analyser mode.
    @State private var sceneScopeExpanded = false
    /// A left swipe from the monitor folds it into a small circular launcher;
    /// it does not turn the analyser off or discard the selected scope mode.
    @State private var sceneScopeCollapsed = false
    @State private var previewZoomOrigin: CGFloat?
    @State private var previewZoomRulerVisible = false
    @State private var previewZoomDismissWorkItem: DispatchWorkItem?
    @State private var focusTarget: CGPoint?
    @State private var focusTargetDismissWorkItem: DispatchWorkItem?
    @State private var focusInspector = false
    /// SwiftUI can deliver a tap after a completed long press. Track that
    /// completion so holding MF never also flips the lens back to AF.
    @State private var focusHoldRecognized = false
    @State private var focusControlPressed = false
    @State private var focusHoldDragStart: Double?
    @State private var exposureInspector = false
    @State private var exposureTarget = CGPoint(x: 0.5, y: 0.5)
    @State private var exposureTargetPulse: CGFloat = 1
    @State private var exposureTargetDragStartBias: Float?
    @State private var exposureTargetLastStep = 0
    @State private var colorDockExpanded = false
    @State private var cameraColorProfilesOpen = false
    @State private var cameraColorEditorOpen = false
    @State private var cameraColorEditorSlot: Int?
    @State private var colorWheelExpanded = false
    @State private var mousepadColorLookIndex = 0
    @State private var mousepadColorLookName: String?
    /// The image-based Color workspace is a separate full-screen task. It
    /// never attaches the optional live camera color renderer while open.
    @State private var colorWorkspaceOpen = false
    @StateObject private var colorControls = ColorDockControls()
    @State private var showGallery = false
    @State private var openShortcutSide: ShortcutSide?
    @State private var shortcutAdjustment: ShortcutAdjustment?

    private var adjustmentExpanded: Bool { expandedDock != nil }
    /// A scope is bright while active and fades back after an outside tap.
    @State private var sceneScopeFocused = false
    /// The scope picker appears at the last held point, so its selected middle
    /// row is exactly under the user's thumb instead of at a fixed corner.
    @State private var sceneScopeMenuLocation: CGPoint?

    /// The scope choice is persisted as a small preference, while the costly
    /// frame analyser is controlled separately by CameraController.
    private var sceneScopeMode: SceneScopeMode {
        SceneScopeMode(rawValue: savedSceneScopeMode) ?? .off
    }

    /// New profiles always target the first empty visible CC slot. The saved
    /// recipe itself is written only by the editor's explicit Save action.
    private var nextCustomColorSlot: Int? {
        Array(colors.quickSlots.indices.prefix(5)).first(where: { colors.quickSlots[$0] == nil })
    }

    var body: some View {
        GeometryReader { proxy in
            let portrait = proxy.size.height > proxy.size.width
            // Fixed width: an open tool must never push the live camera into
            // the charcoal control rectangle or move that rectangle itself.
            // This width is deliberately constant. Gallery, Record, and
            // Settings share its one vertical control column; the live camera
            // image must never move into this charcoal surface.
            /// The visible right-hand mousepad is exactly 160 points wide.
            let rightControls: CGFloat = 160
            let leadingNotch: CGFloat = portrait ? 0 : 39
            let previewFrame = PreviewLayout.frame(in: proxy.size, portrait: portrait,
                                                  safeLeft: orientation.windowSafeAreaInsets.left,
                                                  safeRight: orientation.windowSafeAreaInsets.right,
                                                  adjustmentExpanded: adjustmentExpanded, rightControls: rightControls,
                                                  leadingNotch: leadingNotch)
            // Reserve outside margins for the statistics/dial and capture controls.
            let leftInset = max(12, orientation.windowSafeAreaInsets.left)
            // The color dock belongs to the live camera rectangle, not to the
            // full phone. The remaining trailing width is for thumb controls.
            /// The viewfinder stops before both the black notch and mousepad.
            /// `PreviewLayout` owns the same geometry used by the guides.
            let cameraWidth = previewFrame.width
            // The Audio inspector intentionally overflows its compact
            // launcher while keeping neighbouring HUD geometry fixed. The
            // outside-tap catcher needs this full region to avoid dismissing
            // Audio while a person selects Input, Output, or channel mode.
            let audioInspectorHitRegion = CGRect(
                x: previewFrame.minX,
                y: previewFrame.maxY - 250,
                width: 300,
                height: 250
            )
            // `leadingNotch` is an internal layout inset, but the physical
            // black bezel is every point from the screen edge to the actual
            // preview edge. Use that real width for hit-testing and to keep
            // the parked circle centered on the actual image boundary.
            let monitoringBezelWidth = max(leadingNotch, previewFrame.minX)
            // Balls live fully inside the preview—never in the black bezel—
            // with a small four-point inset from the image's left edge.
            let parkedBallX = previewFrame.minX + 32
            // These are the actual centers of the fixed left monitoring rail,
            // not guessed percentages of the display. A tucked notch must sit
            // in the exact row its card occupies when visible.
            let railTop: CGFloat = 9
            let storageNotchY = previewFrame.minY + railTop + 32
            let scopeNotchY = previewFrame.maxY + railTop - 103
            let audioNotchY = previewFrame.maxY + railTop - 38
            let controlSurfaceFrame = CGRect(x: proxy.size.width - rightControls, y: 0,
                                             width: rightControls, height: proxy.size.height)
            let controlSurfaceLeading = controlSurfaceFrame.minX
            /// + / Record / − are centered on this exact 160-point mousepad.
            let captureCenter = CGPoint(x: controlSurfaceFrame.midX, y: controlSurfaceFrame.midY)
            /// Matching circles at the top/bottom of the thumb rail use a
            /// slightly smaller vertical inset, leaving more breathing room
            /// around the centered Record column.
            let railAccessoryDiameter: CGFloat = 41
            let railEdgePadding = (rightControls - railAccessoryDiameter) / 2
            let railVerticalEdgePadding = railEdgePadding * 0.75
            let flipAccessoryY = railVerticalEdgePadding + railAccessoryDiameter / 2
            let colorAccessoryY = proxy.size.height - railVerticalEdgePadding - railAccessoryDiameter / 2
            // 16:9 is shown as a true edge-to-edge preview crop: the camera
            // image fills the whole rounded viewport, with no blurred guide
            // bands or leftover edges. This changes preview only, not output.
            let ratioPreviewZoom: CGFloat = 1
            ZStack {
                // A physical black notch at the leading edge. It is outside
                // the live viewport, matching the space reserved on the right.
                if !portrait {
                    Color.black
                        .frame(width: monitoringBezelWidth, height: proxy.size.height)
                        .position(x: monitoringBezelWidth / 2, y: proxy.size.height / 2)
                        .allowsHitTesting(false)

                    // A folded widget becomes its own padded icon ball. It
                    // is the only recall target—there is no separate rail
                    // swipe or precision invisible hit zone.
                    if storageCollapsed {
                        parkedMonitoringBall(y: storageNotchY, ballX: parkedBallX,
                                             icon: "internaldrive", target: .storage,
                                             expandAtX: proxy.size.width / 2)
                            .zIndex(28)
                    }
                    if sceneScopeCollapsed {
                        parkedMonitoringBall(y: scopeNotchY, ballX: parkedBallX,
                                             icon: "chart.bar.xaxis", target: .scope,
                                             expandAtX: proxy.size.width / 2)
                            .zIndex(28)
                    }
                    if audioCollapsed {
                        parkedMonitoringBall(y: audioNotchY, ballX: parkedBallX,
                                             icon: "waveform", target: .audio,
                                             expandAtX: proxy.size.width / 2)
                            .zIndex(28)
                    }
                }
                viewfinder
                    .scaleEffect(ratioPreviewZoom)
                    .frame(width: cameraWidth, height: proxy.size.height)
                    .overlay {
                        if !camera.focusAuto {
                            Text("PEAK")
                                .font(.system(size: 8, weight: .bold, design: .rounded))
                                .foregroundStyle(.red.opacity(0.9))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(.black.opacity(0.28), in: Capsule())
                                .padding(10)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                        if camera.exposureLocked {
                            // AE is a direct target gesture, not a second
                            // numeric ruler. Up/right raises it; down/left lowers it.
                            let targetSize = 44 * exposureTargetPulse
                            let halfSize = targetSize / 2
                            ZStack {
                                RoundedRectangle(cornerRadius: 5)
                                    .stroke(.yellow, lineWidth: 1.5)

                                // Keep the established compact lock typeface,
                                // but expose the actual EV correction being
                                // held. This updates as the target is swiped.
                                Text(lockedExposureReadout)
                                    .font(.system(size: 8, weight: .semibold))
                                    .foregroundStyle(.yellow)
                                    .monospacedDigit()
                                    .allowsHitTesting(false)
                            }
                                .frame(width: targetSize, height: targetSize)
                                // Keep the visual square precise, but give a
                                // thumb a forgiving transparent touch area.
                                .padding(28)
                                .contentShape(Rectangle())
                                .position(x: min(cameraWidth - halfSize, max(halfSize, exposureTarget.x * cameraWidth)),
                                          y: min(proxy.size.height - halfSize, max(halfSize, exposureTarget.y * proxy.size.height)))
                                .highPriorityGesture(DragGesture(minimumDistance: 4)
                                    .onChanged { drag in
                                        let horizontal = drag.translation.width
                                        let vertical = drag.translation.height
                                        let primary = abs(horizontal) >= abs(vertical) ? horizontal : -vertical
                                        // Size follows the live gesture: upward/rightward travel
                                        // grows towards 1.5×, while downward/leftward travel
                                        // contracts towards 0.8×. It returns to neutral on release.
                                        let travel = min(1, abs(primary) / 96)
                                        let scale = primary >= 0 ? 1 + 0.5 * travel : 1 - 0.2 * travel
                                        withAnimation(.interactiveSpring(response: 0.16, dampingFraction: 0.82)) {
                                            exposureTargetPulse = scale
                                        }
                                        if exposureTargetDragStartBias == nil {
                                            exposureTargetDragStartBias = camera.exposureBias
                                            exposureTargetLastStep = 0
                                        }
                                        // Eight points per 0.1 EV puts the full ±3.0 range
                                        // inside one ordinary thumb sweep instead of requiring
                                        // more vertical travel than the viewfinder offers.
                                        let step = Int((primary / 8).rounded(.towardZero))
                                        guard step != exposureTargetLastStep,
                                              let startBias = exposureTargetDragStartBias else { return }
                                        exposureTargetLastStep = step
                                        camera.setExposureBias(startBias + Float(step) * 0.1)
                                    }
                                    .onEnded { drag in
                                        exposureTargetDragStartBias = nil
                                        exposureTargetLastStep = 0
                                        withAnimation(.spring(response: 0.25, dampingFraction: 0.75)) {
                                            exposureTargetPulse = 1
                                        }
                                    })
                                .accessibilityLabel("Locked exposure target")
                                .accessibilityHint("Swipe up or right to raise exposure. Swipe down or left to lower exposure.")
                        } else if let target = focusTarget {
                            RoundedRectangle(cornerRadius: 5)
                                .stroke(.yellow, lineWidth: 1.5)
                                .frame(width: 44, height: 44)
                                .position(x: min(cameraWidth - 24, max(24, target.x * cameraWidth)),
                                          y: min(proxy.size.height - 24, max(24, target.y * proxy.size.height)))
                                .allowsHitTesting(false)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: portrait ? 0 : 22, style: .continuous))
                    .position(x: previewFrame.midX, y: proxy.size.height / 2)
                CompositionOverlay(safeLeft: orientation.windowSafeAreaInsets.left, safeRight: orientation.windowSafeAreaInsets.right,
                                   adjustmentExpanded: adjustmentExpanded, rightControls: rightControls,
                                   leadingNotch: leadingNotch,
                                   grid: .thirds, gridDensity: 3, levelEnabled: true,
                                   roll: camera.levelRoll, pitch: camera.levelPitch, levelIsCentered: camera.levelIsCentered, isPortrait: portrait)

                // Draw the mousepad above the preview and its composition
                // guides. The viewport no longer underlaps it, but rendering
                // this surface last keeps the boundary visually unambiguous.
                if !portrait {
                    RoundedRectangle(cornerRadius: 28, style: .continuous)
                        .fill(InCamTheme.graphite.opacity(0.96))
                        .overlay {
                            RoundedRectangle(cornerRadius: 28, style: .continuous)
                                .stroke(.white.opacity(0.10), lineWidth: 1)
                        }
                        .frame(width: controlSurfaceFrame.width, height: controlSurfaceFrame.height)
                        .position(x: controlSurfaceFrame.midX, y: controlSurfaceFrame.midY)
                        .allowsHitTesting(false)
                }

                if adjustmentExpanded || focusInspector || exposureInspector || (AppFeatureAvailability.cameraColors && colorDockExpanded) || cameraColorProfilesOpen || cameraColorEditorOpen || audioInspectorOpen || showFormatChoices || showScopeChoices || sceneScopeFocused || colorWheelExpanded || colorWorkspaceOpen {
                    transientControlsDismissalLayer(
                        cameraLeft: previewFrame.minX,
                        cameraWidth: cameraWidth,
                        height: proxy.size.height,
                        protectedAudioRegion: audioInspectorOpen ? audioInspectorHitRegion : nil
                    )
                }

                // An open Audio or Scope inspector floats over the existing
                // HUD. This non-interactive gradient separates the panel from
                // the live image without moving any neighbouring control.
                if audioInspectorOpen || sceneScopeExpanded {
                    LinearGradient(
                        colors: [.black.opacity(0.06), .black.opacity(0.50)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    .frame(width: previewFrame.width, height: previewFrame.height)
                    .clipShape(RoundedRectangle(cornerRadius: portrait ? 0 : 22, style: .continuous))
                    .position(x: previewFrame.midX, y: previewFrame.midY)
                    .allowsHitTesting(false)
                    .transition(.opacity)
                    .zIndex(3)
                }

                mainCameraOverlay(previewFrame: previewFrame, portrait: portrait, leftInset: leftInset)

                if !portrait {
                    // Keep the exposure column on the camera preview's right
                    // side, then center it vertically within that preview.
                    statisticsRail
                        .frame(width: 64)
                        .position(x: previewFrame.maxX - 36, y: previewFrame.midY)
                        .zIndex(5)
                }

                elapsedReadout
                    .position(x: previewFrame.midX,
                              // Give the 12-point timecode 1.5× its former
                              // landscape top breathing room, independent of
                              // the Audio card's alignment.
                              y: previewFrame.minY + (portrait ? max(24, orientation.windowSafeAreaInsets.top + 22) : 22))
                    .allowsHitTesting(false)
                    .zIndex(4)

                if !portrait && showScopeChoices {
                    SceneScopeChoiceColumn(selection: sceneScopeMode, onSelect: updateSceneScopeFromPicker)
                        // The held scope is the source of this point. The
                        // current selection is the column's center item.
                        .position(sceneScopeMenuLocation ?? CGPoint(x: previewFrame.minX + 190,
                                                                     y: previewFrame.minY + 250))
                        .zIndex(8)
                }

                if !portrait {
                    // Tap cycles a visible preview look directly on the
                    // mousepad. Holding opens the separate editor page.
                    ColorWorkspaceLauncher(
                        diameter: railAccessoryDiameter,
                        activeLookName: mousepadColorLookName,
                        onTap: {
                            dismissAdjustment()
                            audioInspectorOpen = false
                            showFormatChoices = false
                            showScopeChoices = false
                            cycleMousepadColorLook()
                        },
                        onOpenWorkspace: {
                            colorWheelExpanded = false
                            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
                                colorWorkspaceOpen = true
                            }
                        }
                    )
                    // Color Profiles is the bottom counterpart to the flip
                    // button. Its bottom gap equals the rail's side gap.
                    .position(x: captureCenter.x,
                              y: colorAccessoryY)
                    .zIndex(7)

                    if let mousepadColorLookName {
                        Text(mousepadColorLookName.uppercased())
                            .font(.system(size: 8, weight: .bold, design: .rounded))
                            .foregroundStyle(.yellow)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(.black.opacity(0.62), in: Capsule())
                            .position(x: captureCenter.x - 54,
                                      y: colorAccessoryY)
                            .transition(.scale(scale: 0.84).combined(with: .opacity))
                        .zIndex(7)
                    }
                }

                if !portrait {
                    // Flip is a full-size circular rail accessory at the top,
                    // opposite the Color Profiles circle at the bottom.
                    CameraFlipControl(diameter: railAccessoryDiameter)
                        .position(x: captureCenter.x, y: flipAccessoryY)
                        .zIndex(7)
                    modeToggle
                        .position(x: controlSurfaceLeading + 28, y: 42)
                    if AppFeatureAvailability.settings {
                        settingsButton
                            // Settings, Record, and Gallery share one fixed
                            // vertical column through the grey control surface.
                            .position(x: captureCenter.x, y: 42)
                    }
                    if !focusInspector && !adjustmentExpanded && !colorDockExpanded {
                        // The MF pad intentionally takes Record's place while
                        // its ruler is open. Tapping that pad closes the ruler
                        // and returns the normal Record control—no overlap.
                        if previewZoomRulerVisible {
                            VerticalZoomPanel { hidePreviewZoomRuler() }
                                .position(captureCenter)
                                .zIndex(4)
                        } else {
                            // This full-size container is the actual mousepad
                            // rectangle. Its child rocker is aligned in local
                            // coordinates, making the + / Record / − column
                            // coincide exactly with the container's centre.
                            ZStack {
                                LandscapeCaptureCluster(onZoomBegin: { dismissAdjustment(); colorDockExpanded = false })
                            }
                            .frame(width: controlSurfaceFrame.width, height: controlSurfaceFrame.height)
                            // Use the measured mousepad centre, not a preview
                            // or screen-edge calculation, for every rocker
                            // control in this column.
                            .position(x: captureCenter.x, y: captureCenter.y)
                                .zIndex(4)
                        }
                    }
                    if focusInspector {
                        ManualFocusHoldControl(position: Binding(get: { Double(camera.focusPosition) }, set: {
                            camera.setFocus(auto: false, position: Float($0))
                        }))
                        // Keep the focused ruler beside the AF/MF control,
                        // rather than replacing the whole right-side record
                        // surface with a focus page.
                        .position(x: previewFrame.maxX - 48, y: previewFrame.maxY - 126)
                        .transition(.opacity.combined(with: .scale(scale: 0.94, anchor: .bottomTrailing)))
                        .zIndex(6)
                    } else if AppFeatureAvailability.cameraColors && colorDockExpanded {
                        RightColorAdjustment(controls: colorControls)
                            .position(captureCenter)
                            .zIndex(5)
                    }
                    // Gallery remains in the fixed right column beneath the
                    // Settings / Record column.
                    rightColumnUtilities
                        // Mirror Settings' 16-point outer padding at the
                        // bottom instead of giving Gallery an oversized gap.
                        .position(x: captureCenter.x, y: proxy.size.height - 42)
                        .zIndex(8)
                    // Custom Colors lives at the lower leading edge of the
                    // image; its launcher is the only persistent color UI.
                    if AppFeatureAvailability.cameraColors {
                        CameraColorProfileLauncher(
                            isDockExpanded: $cameraColorProfilesOpen,
                            onAdd: {
                                guard let slot = nextCustomColorSlot else { return }
                                colorDockExpanded = false
                                dismissAdjustment()
                                colorControls.prepareNewCustomColor(at: slot)
                                colorControls.cameraColorsEnabled = true
                                cameraColorEditorSlot = slot
                                cameraColorEditorOpen = true
                            },
                            onLoad: { slot in
                                colorControls.selectCustomColor(at: slot, savedSlots: colors.quickSlots)
                                colorControls.cameraColorsEnabled = true
                                cameraColorProfilesOpen = false
                            },
                            onEdit: { slot in
                                colorControls.selectCustomColor(at: slot, savedSlots: colors.quickSlots)
                                cameraColorEditorSlot = slot
                                cameraColorEditorOpen = true
                            },
                            onDelete: { slot in
                                colors.deleteQuick(at: slot)
                                if colorControls.loadedCustomSlot == slot {
                                    colorControls.loadedCustomSlot = nil
                                    colorControls.cameraColorsEnabled = false
                                }
                            }
                        )
                            .position(x: previewFrame.minX + leftInset + 48, y: proxy.size.height - 48)
                            .zIndex(6)
                    }
                }

                // Creating a profile is a real page, not a compact camera
                // popover: the reference image and all three HSL bars remain
                // visible without competing with the viewfinder controls.
                if AppFeatureAvailability.cameraColors,
                   cameraColorEditorOpen,
                   let slot = cameraColorEditorSlot {
                    CameraColorProfileEditorPage(controls: colorControls,
                                                  slot: slot,
                                                  isPresented: $cameraColorEditorOpen,
                                                  isDockExpanded: $cameraColorProfilesOpen)
                        .ignoresSafeArea()
                        .zIndex(30)
                }

                if expandedDock == .zoom {
                    VerticalZoomPanel { expandedDock = nil }
                        .position(x: portrait ? proxy.size.width - max(14, proxy.safeAreaInsets.trailing) - 48
                                              : leftInset + 146,
                                  y: proxy.size.height / 2)
                        .zIndex(5)
                } else if !portrait, expandedDock != nil {
                    CameraDock(expanded: $expandedDock, page: $controlPage, thumb: true, rail: true)
                        .environment(\.verticalCameraRuler, true)
                        .frame(width: 64)
                        // CAMERA's heading occupies 28 points above the three readouts.
                        .position(captureCenter)
                        .zIndex(5)
                } else if controlLayout == .floating, expandedDock != nil {
                    FloatingCameraControls(expanded: $expandedDock, page: $controlPage,
                                           viewport: proxy.size, safeArea: proxy.safeAreaInsets)
                        .zIndex(2)
                }
                // Recording is signalled by the timer and capture control.
                // There is intentionally no red perimeter around the image.
            }
            .background(.black)
            .background(CameraOrientationReader())
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: adjustmentExpanded)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: colorDockExpanded)
        }
        .ignoresSafeArea()
        .foregroundStyle(InCamTheme.ivory)
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .modifier(PhysicalCaptureEventModifier(
            enabled: scenePhase == .active && !showSettings && !showGallery,
            capture: { camera.capture() }
        ))
        .onAppear {
            if !photoEnabled && camera.mode == .photo && !camera.isRecording { camera.toggleMode() }
            camera.setCaptureRotation(orientation.rotationAngle)
            camera.setLevelInterfaceOrientation(orientation.interfaceOrientation)
            camera.setLevelMonitoringEnabled(true)
            // Queue saved assist preferences before camera.start(). This lets
            // CameraController attach an enabled scope in its first session
            // transaction rather than beginning preview and reconfiguring it
            // immediately afterward.
            camera.prepareViewfinderStartup(
                scopeMode: sceneScopeMode,
                focusPeakingEnabled: !camera.focusAuto
            )
            updateOutputFraming()
            updateCameraActivity()
            if AppFeatureAvailability.cameraColors {
                camera.setCameraColorRecipe(colorControls.recipe)
            } else {
                // Keep stored recipes untouched while forcing the active preview path
                // to native, neutral camera output for the paused state.
                colorDockExpanded = false
                camera.setCameraColorsPreviewEnabled(false)
                camera.setCameraColorRecipe(CameraColorRecipe(name: "Paused Camera Colors"))
            }
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--show-controls") { expandedDock = .whiteBalance }
            if ProcessInfo.processInfo.arguments.contains("--show-iso") { controlPage = .iso; expandedDock = .iso }
            if ProcessInfo.processInfo.arguments.contains("--show-shutter") { controlPage = .shutter; expandedDock = .shutter }
            if ProcessInfo.processInfo.arguments.contains("--show-zoom") { openZoom() }
            if AppFeatureAvailability.cameraColors,
               ProcessInfo.processInfo.arguments.contains("--show-colors") { colorDockExpanded = true }
            if AppFeatureAvailability.cameraColors && AppFeatureAvailability.basicColorControls,
               ProcessInfo.processInfo.arguments.contains("--show-saturation") {
                colorControls.selection = "Saturation"
                colorDockExpanded = true
            }
            if AppFeatureAvailability.cameraColors,
               ProcessInfo.processInfo.arguments.contains("--show-color-mix") {
                colorControls.selection = "Color Mix"
                colorDockExpanded = true
            }
            if ProcessInfo.processInfo.arguments.contains("--show-exposure") { openExposure(at: CGPoint(x: 0.5, y: 0.5)) }
            if ProcessInfo.processInfo.arguments.contains("--show-exposure-right") { openExposure(at: CGPoint(x: 0.98, y: 0.5)) }
            if ProcessInfo.processInfo.arguments.contains("--show-grids") { grid = .thirds }
            #endif
        }
        .onChange(of: orientation.interfaceOrientation) { _, _ in
            focusTarget = nil
            showFormatChoices = false
            camera.setCaptureRotation(orientation.rotationAngle)
            camera.setLevelInterfaceOrientation(orientation.interfaceOrientation)
            openShortcutSide = nil
            shortcutAdjustment = nil
        }
        .onChange(of: camera.focusAuto) { _, isAuto in camera.setFocusPeakingEnabled(!isAuto) }
        .onChange(of: savedSceneScopeMode) { _, _ in camera.setSceneScopeMode(sceneScopeMode) }
        .onChange(of: colorControls.recipe) { _, recipe in
            guard AppFeatureAvailability.cameraColors else { return }
            camera.setCameraColorRecipe(recipe)
        }
        .onChange(of: camera.logModeEnabled) { _, enabled in
            // Do not leave a hidden Saturation/Contrast dial active in Log.
            if enabled && ["Saturation", "Contrast"].contains(colorControls.selection) {
                colorControls.selection = AppFeatureAvailability.basicColorControls ? "Clarity" : "Color Mix"
            }
            if AppFeatureAvailability.cameraColors {
                camera.setCameraColorRecipe(colorControls.recipe)
            }
        }
        .onChange(of: camera.isRecording) { _, recording in
            orientation.setRecording(recording)
            if !recording { updateOutputFraming() }
        }
        .onChange(of: camera.exposureLocked) { _, locked in
            dismissAdjustment()
            if locked { colorDockExpanded = false }
            // Exposure compensation lives on the yellow target itself; no
            // separate AE dial or numerical readout is presented.
            exposureInspector = false
        }
        .onChange(of: photoEnabled) { _, enabled in
            if !enabled && camera.mode == .photo && !camera.isRecording { camera.toggleMode() }
        }
        .onChange(of: orientation.errorMessage) { _, message in
            if let message { camera.lastError = message; orientation.errorMessage = nil }
        }
        .onChange(of: expandedDock) { _, item in
            if item != nil {
                focusInspector = false
                exposureInspector = false
                colorDockExpanded = false
                openShortcutSide = nil
                shortcutAdjustment = nil
            }
        }
        .onChange(of: colorDockExpanded) { _, expanded in
            guard AppFeatureAvailability.cameraColors else {
                camera.setCameraColorsPreviewEnabled(false)
                return
            }
            camera.setCameraColorsPreviewEnabled(expanded)
            if expanded {
                dismissAdjustment()
                openShortcutSide = nil
                shortcutAdjustment = nil
            }
        }
        .onChange(of: cameraColorProfilesOpen) { _, open in
            if open {
                // The circular Add control never shares the right inspector or
                // activates the optional Camera Colors preview renderer.
                colorDockExpanded = false
                dismissAdjustment()
            }
        }
        .onChange(of: controlLayout) { _, _ in expandedDock = nil }
        .onChange(of: scenePhase) { _, _ in updateCameraActivity() }
        .onChange(of: showSettings) { _, _ in updateCameraActivity() }
        .onChange(of: showGallery) { _, _ in updateCameraActivity() }
        .onDisappear { camera.stop() }
        .overlay {
            if AppFeatureAvailability.settings && showSettings {
                settingsDrawer
                    .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: showSettings)
        .sheet(isPresented: $showGallery) { SavedMediaGallery() }
        .fullScreenCover(isPresented: $colorWorkspaceOpen) {
            CameraColorEditorView(recipe: colorControls.recipe,
                                  sourceSlot: colorControls.loadedCustomSlot)
        }
        .alert("Camera", isPresented: Binding(
            get: { camera.lastError != nil },
            set: { if !$0 { camera.lastError = nil } }
        )) { Button("OK", role: .cancel) { camera.lastError = nil } }
          message: { Text(camera.lastError ?? "") }
    }

    /// Settings fills the display while keeping a faint live viewfinder behind
    /// the 90% material. Empty space around its tiles dismisses it, avoiding
    /// a competing upward gesture near the system app switcher.
    private var settingsDrawer: some View {
        GeometryReader { proxy in
            SettingsView(onDismiss: { showSettings = false }, backdropOpacity: 0.90)
                .frame(width: proxy.size.width, height: proxy.size.height)
                .accessibilityIdentifier("settings.drawer")
        }
        .ignoresSafeArea()
    }

    /// Keeps the portrait controls, left-side capture stack, and AF/readout
    /// rail out of the already large camera geometry view. Besides making the
    /// screen easier to review, this gives Swift a small unit to compile for
    /// physical devices rather than one monolithic inferred view type.
    // Composes all live-view overlays above the preview using the measured display geometry.
    private func mainCameraOverlay(previewFrame: CGRect, portrait: Bool, leftInset: CGFloat) -> some View {
        VStack(spacing: 0) {
            if portrait { topBar(isPortrait: true) }
            Spacer(minLength: 20)
            if portrait { portraitCaptureCluster }
            bottomControls(isPortrait: portrait)
        }
        .padding(12)
        .frame(width: previewFrame.width, height: previewFrame.height)
        .overlay {
            if !portrait {
                // Keep monitoring controls against the left safe area.
                // Give the monitoring cards a deliberate positive inset from
                // the preview edge. Their former negative offset made the
                // Storage, Scope, and Audio cards feel pressed into the bezel.
                let railLeading: CGFloat = 8
                // The first monitoring row shares the timer's visual band.
                // A 34-point top row centered on the 26-point timer band.
                let railTop: CGFloat = 9
                leftCaptureToolStack
                    // A fixed top-left frame keeps the Audio launcher locked
                    // in place. Its inspector therefore grows only downward.
                    .padding(.bottom, railTop)
                    .frame(width: previewFrame.width, height: previewFrame.height, alignment: .topLeading)
                    .offset(x: railLeading, y: railTop)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if !portrait {
                // AF/MF is an on-screen tool, so it lives at the camera's
                // lower-right corner rather than competing with the readouts.
                previewFocusModes
                    .padding(.trailing, 12)
                    .padding(.bottom, 18)
            }
        }
        .position(x: previewFrame.midX, y: previewFrame.midY)
        .zIndex(4)
    }

    /// The upper-left stack keeps capture monitoring in one left-aligned
    /// column: L/R audio, storage/time, composition controls and scopes.
    private var leftCaptureToolStack: some View {
        VStack(alignment: .leading, spacing: 7) {
            CaptureInfoCard(isExpanded: $showFormatChoices,
                            isCollapsed: $storageCollapsed,
                            revealProgress: storageRevealProgress) {
                dismissAdjustment()
                clearFocusTarget()
                showScopeChoices = false
                audioInspectorOpen = false
                sceneScopeExpanded = false
                sceneScopeFocused = false
            }
            // Keep ordinary left-side controls fixed at the top. The scope
            // and lower audio meter are independent overlays, so their
            // expansion never pushes Grid or capture-format controls.
            Spacer(minLength: 0)
            SceneScopeTool(mode: sceneScopeMode,
                           redSamples: camera.sceneScopeRedSamples,
                           greenSamples: camera.sceneScopeGreenSamples,
                           blueSamples: camera.sceneScopeBlueSamples,
                           isExpanded: $sceneScopeExpanded,
                           isCollapsed: $sceneScopeCollapsed,
                           revealProgress: sceneScopeRevealProgress,
                           isFocused: $sceneScopeFocused,
                           onTap: activateSceneScope,
                           onRestore: restoreSceneScopeFromNotch,
                           onSwipe: toggleSceneScopeMode) { location in
                dismissAdjustment()
                clearFocusTarget()
                showFormatChoices = false
                sceneScopeFocused = true
                sceneScopeMenuLocation = location
                showScopeChoices = true
            }
            // Leave a gap between the monitor and the lower audio launcher.
            .padding(.bottom, 8)
            audioMeterLauncher
                .padding(.bottom, 18)
        }
    }

/// Audio is a compact horizontal indicator at rest. Tapping it reveals quick
/// settings without leaving the live camera screen.
    private var audioMeterLauncher: some View {
        AudioMeterLauncher(levels: camera.audioLevels,
                           isExpanded: audioInspectorOpen,
                           isCollapsed: $audioCollapsed,
                           revealProgress: audioRevealProgress) {
            toggleAudioInspector()
        }
    }

    private var storageRevealProgress: CGFloat {
        monitoringRevealTarget == .storage && storageCollapsed ? monitoringRevealProgress : 0
    }

    private var sceneScopeRevealProgress: CGFloat {
        monitoringRevealTarget == .scope && sceneScopeCollapsed ? monitoringRevealProgress : 0
    }

    private var audioRevealProgress: CGFloat {
        monitoringRevealTarget == .audio && audioCollapsed ? monitoringRevealProgress : 0
    }

    @ViewBuilder
    private var viewfinder: some View {
        if camera.authorization == .authorized {
            CameraPreview(camera: camera, onFocusHold: { devicePoint, displayPoint in
                camera.focus(at: devicePoint)
                showFocusTarget(at: displayPoint)
            }, onExposureTap: { devicePoint, displayPoint in
                openExposure(at: displayPoint, devicePoint: devicePoint)
            }, onZoomPinch: { scale, finished in
                handlePreviewPinchZoom(scale: scale, finished: finished)
            })
                // Basic recipe controls use SwiftUI's compositor over the
                // native preview layer. The Metal Color Mix view already
                // includes these values through RecipeRenderer, so never
                // apply them a second time while it is active.
                // The Color dock itself is lightweight. Keep these costly
                // per-frame SwiftUI compositors off while its basic renderer
                // is paused, so opening the app does not burden the preview.
                .saturation(AppFeatureAvailability.cameraColors && AppFeatureAvailability.basicColorControls && !camera.selectiveColorPreviewActive && !camera.logModeEnabled ? 1 + colorControls.recipe.saturation : 1)
                .contrast(AppFeatureAvailability.cameraColors && AppFeatureAvailability.basicColorControls && !camera.selectiveColorPreviewActive && !camera.logModeEnabled ? 1 + colorControls.recipe.contrast + max(0, colorControls.recipe.clarity) * 0.20 : 1)
                .blur(radius: AppFeatureAvailability.cameraColors && AppFeatureAvailability.basicColorControls && !camera.selectiveColorPreviewActive ? max(0, -colorControls.recipe.clarity) * 1.4 : 0)
                .accessibilityIdentifier("camera.preview")
                .accessibilityLabel("Camera preview")
                .accessibilityHint("Tap to lock exposure. Touch and hold a subject for one second to focus.")
                .accessibilityAction(named: Text("Focus at center")) {
                    camera.focus(at: CGPoint(x: 0.5, y: 0.5))
                    showFocusTarget(at: CGPoint(x: 0.5, y: 0.5))
                }
                .accessibilityAction(named: Text("Lock exposure at center")) { openExposure(at: CGPoint(x: 0.5, y: 0.5)) }
                .ignoresSafeArea()
                .overlay(alignment: .top) {
                    if let message = camera.health.message {
                        Text(message)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(InCamTheme.ivory)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(.black.opacity(0.58), in: Capsule())
                            .padding(.top, 12)
                            .allowsHitTesting(false)
                            .accessibilityLabel(message)
                    }
                }
        } else {
            ZStack {
                LinearGradient(colors: [.black, Color(white: 0.16), .black], startPoint: .topLeading, endPoint: .bottomTrailing)
                VStack(spacing: 10) {
                    Image(systemName: "camera.aperture").font(.system(size: 34, weight: .light))
                    Text(camera.authorization == .denied ? "Camera access is required" : "Preparing camera")
                        .font(.system(size: 13, weight: .medium, design: .rounded))
                }.foregroundStyle(InCamTheme.ivory.opacity(0.7))
            }
        }
    }

    // Builds the top status row containing timer, focus mode and compact exposure readouts.
    private func topBar(isPortrait: Bool) -> some View {
        VStack(spacing: 4) {
            if isPortrait { Color.clear.frame(height: 36) }
            HStack(spacing: 8) {
                HStack {
                    exposureReadouts
                    Spacer()
                }
                if !isPortrait { modeAndSettings }
            }.frame(height: 44)
            if isPortrait {
                HStack {
                    modeAndSettings
                }
            }
        }
        .shadow(color: .black.opacity(0.7), radius: 3, y: 1)
    }

    private var elapsedReadout: some View {
        Text(camera.mode == .video ? format(camera.elapsed) : "PHOTO")
            .font(.system(size: 12, weight: .semibold, design: .monospaced))
            .foregroundStyle(camera.isRecording ? InCamTheme.record : InCamTheme.ivory.opacity(0.76))
            .accessibilityIdentifier("status.elapsed")
    }

    private var lockedExposureReadout: String {
        String(format: "%+.1f", camera.exposureBias)
    }

    private var exposureReadouts: some View {
        VStack(spacing: 8) {
            statusButton("WB", value: "\(Int(camera.temperature)) K", page: .whiteBalance)
            statusButton("TINT", value: String(format: "%+.0f", camera.tint / 12), page: .tint)
            statusButton("SHUTTER", value: shutterReadout, page: .shutter)
            statusButton("ISO", value: isoReadout, page: .iso)
        }
    }

    private var shutterReadout: String {
        // Speed mode reflects the live automatic exposure. Angle mode holds
        // its chosen value steady until the person changes shutter or FPS.
        if camera.shutterAngleMode {
            return CameraExposureDefaults.shutterAngleLabel(camera.shutterAngleDegrees)
        }
        let displaySeconds = camera.exposureSeconds
        let seconds = CameraExposureDefaults.displayDuration(
            for: displaySeconds,
            frameRate: camera.frameRate,
            angleMode: camera.shutterAngleMode,
            supportedRange: camera.capabilities.manualExposureRange
        )
        guard seconds.isFinite, seconds > 0 else { return "—" }
        return CameraExposureDefaults.speedLabel(seconds)
    }

    /// ISO preserves the selected discrete stop. The hardware may meter a
    /// value between stops while Auto is enabled.
    private var isoReadout: String {
        "\(Int(camera.iso.rounded()))"
    }

    // Creates one tappable compact readout that opens its associated adjustment page.
    private func statusButton(_ title: String, value: String, page: CameraControlPage) -> some View {
        Button {
            controlPage = page
            expandedDock = page.dockItem
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(title).font(.system(size: 9, weight: .semibold))
                    Spacer()
                    Image(systemName: "chevron.right").font(.system(size: 8, weight: .bold))
                }
                HStack {
                    // Yellow carries the complete Auto state on the compact
                    // camera readout. Manual values stay ivory, so the old
                    // duplicated A / M letters are no longer needed.
                    Text(value)
                        .font(.system(size: 10, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(autoState(for: page) ? .yellow : InCamTheme.ivory)
                    Spacer(minLength: 2)
                }
            }
            .padding(.horizontal, 10).frame(width: 112, height: 44)
            .glass(in: RoundedRectangle(cornerRadius: 12))
            .contentShape(Rectangle())
        }
        .buttonStyle(PressScaleStyle())
        .accessibilityLabel(page.title(for: camera.mode))
        .accessibilityValue(value)
        .accessibilityHint("Open the shared adjustment box")
        .accessibilityIdentifier("status.\(title.lowercased())")
        // A simultaneous recognizer survives the Button's first tap, so a
        // second tap reliably performs the requested reset.
        .simultaneousGesture(TapGesture(count: 2).onEnded { resetControl(page) })
    }

    // Reads the correct automation state for an exposure/focus control page.
    private func autoState(for page: CameraControlPage) -> Bool {
        switch page {
        case .whiteBalance: return camera.whiteBalanceAuto
        case .tint: return camera.tintAuto
        case .shutter: return camera.shutterAuto
        case .iso: return camera.isoAuto
        default: return false
        }
    }

    private var statisticsRail: some View {
        // Values are the usable information here. Tighter rhythm and a
        // slightly larger type size make WB, tint, shutter and ISO readable
        // without pushing the AF control or capture column.
        VStack(alignment: .trailing, spacing: 4) {
            statistic("WB", "\(Int(camera.temperature)) K", auto: camera.whiteBalanceAuto, page: .whiteBalance)
            statistic("TINT", String(format: "%+.0f", camera.tint / 12), auto: camera.tintAuto, page: .tint)
            statistic("SHUTTER", shutterReadout, auto: camera.shutterAuto, page: .shutter)
            statistic("ISO", isoReadout, auto: camera.isoAuto, page: .iso)
            VStack(alignment: .trailing, spacing: 2) {
                Text(camera.aperture > 0 ? String(format: "ƒ%.1f", camera.aperture) : "ƒ—")
                    .font(.system(size: 12, weight: .semibold)).monospacedDigit()
                Text(camera.aperture > 0 ? "FIXED" : "UNAVAILABLE")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(InCamTheme.ivory.opacity(0.42))
            }
            .frame(maxWidth: .infinity, minHeight: 28, alignment: .trailing)
            .opacity(0.42)
            .accessibilityLabel("Lens aperture")
            .accessibilityValue(camera.aperture > 0
                ? String(format: "f %.1f, fixed by this lens", camera.aperture)
                : "Unavailable for the active camera")
        }.buttonStyle(PressScaleStyle())
            .shadow(color: .black, radius: 3, y: 1)
    }

    // Builds one right-aligned camera statistic row that can open the matching dial.
    private func statistic(_ title: String, _ value: String, auto: Bool, page: CameraControlPage) -> some View {
        let isActive = expandedDock != nil && controlPage == page
        return Button {
            let close = isActive
            controlPage = page
            expandedDock = close ? nil : page.dockItem
        } label: { VStack(alignment: .trailing, spacing: 2) {
            // Auto is yellow and Manual is ivory. The scroll/ruler remains
            // the place where a person changes that mode; this rail only
            // reports the result without spending space on A/M labels.
            Text(value)
                .font(.system(size: 13, weight: .semibold))
                .monospacedDigit()
                .lineLimit(1)
        }.frame(maxWidth: .infinity, minHeight: 34, alignment: .trailing).contentShape(Rectangle()) }
        .foregroundStyle(isActive || auto ? .yellow : InCamTheme.ivory)
        .opacity(isActive ? 1 : 0.42)
        .accessibilityLabel(page.title(for: camera.mode)).accessibilityValue(value)
        .accessibilityHint("Open adjustment at the Record button position")
        .accessibilityIdentifier("status.\(title.lowercased())")
        .simultaneousGesture(TapGesture(count: 2).onEnded { resetControl(page) })
    }

    /// Readout and dial double-taps share the same predictable baselines.
    /// The viewfinder itself keeps double-tap for AE Lock and target placement.
    // Restores the selected adjustment page to its intended neutral/automatic state.
    private func resetControl(_ page: CameraControlPage) {
        switch page {
        case .whiteBalance:
            camera.setWhiteBalanceAuto(true)
        case .tint:
            camera.setTint(0)
        case .shutter:
            camera.toggleShutterAngleMode()
        case .iso:
            camera.setISO(100)
        default:
            break
        }
    }

    // Opens the zoom adjustment ruler and hides unrelated transient controls.
    private func openZoom() {
        controlPage = .zoom
        expandedDock = .zoom
    }

    // Closes the expanded dock/inspector while retaining the camera's current values.
    private func dismissAdjustment() {
        focusInspector = false
        exposureInspector = false
        expandedDock = nil
    }

    /// Closes every temporary inspector after an outside double-tap. Keeping
    /// these assignments in a helper avoids an overly complex SwiftUI gesture
    /// closure, which otherwise fails to compile for a physical iPhone target.
    // Clears short-lived overlays such as focus, AE, zoom and temporary pickers after a background tap.
    private func dismissTransientControls() {
        // The scope gets a quicker shrink/fade than the surrounding HUD so a
        // tap on empty preview feels immediately conclusive.
        withAnimation(.easeOut(duration: 0.12)) {
            sceneScopeExpanded = false
            sceneScopeFocused = false
        }
        dismissAdjustment()
        clearFocusTarget()
        colorDockExpanded = false
        cameraColorProfilesOpen = false
        cameraColorEditorOpen = false
        audioInspectorOpen = false
        showFormatChoices = false
        showScopeChoices = false
        sceneScopeMenuLocation = nil
        colorWheelExpanded = false
        colorWorkspaceOpen = false
    }

    /// Audio opens as the only left-side tool inspector. This isolated action
    /// keeps the view-builder closure simple enough for device compilation.
    // Opens or closes the audio inspector while ensuring other expanded controls are dismissed.
    private func toggleAudioInspector() {
        dismissAdjustment()
        clearFocusTarget()
        colorDockExpanded = false
        cameraColorProfilesOpen = false
        showFormatChoices = false
        showScopeChoices = false
        sceneScopeMenuLocation = nil
        // Use one geometry spring in both directions. A fade-based close made
        // the inspector look detached from its compact meter.
        withAnimation(.interpolatingSpring(stiffness: 300, damping: 25)) {
            sceneScopeExpanded = false
            sceneScopeFocused = false
            audioInspectorOpen.toggle()
        }
        colorWheelExpanded = false
    }

    /// Changes one light-weight preview recipe per tap. The optional live
    /// renderer is enabled only for a look with visible adjustments; recording
    /// continues to use the normal ungraded camera output.
    private func cycleMousepadColorLook() {
        let looks = CameraColorRecipe.starters
        guard !looks.isEmpty else { return }
        mousepadColorLookIndex = (mousepadColorLookIndex + 1) % looks.count
        let look = looks[mousepadColorLookIndex]
        colorControls.recipe = look
        colorControls.loadedCustomSlot = nil
        colorControls.cameraColorsEnabled = look.hasVisibleAdjustments
        mousepadColorLookName = look.name
        camera.setCameraColorRecipe(look)
        camera.setCameraColorsPreviewEnabled(look.hasVisibleAdjustments)
    }

    /// Switches the scene analyser. The controller adds its video-data output
    /// only for Waveform/Histogram; Off removes it again to protect startup
    /// and recording responsiveness.
    private func selectSceneScope(_ mode: SceneScopeMode) {
        savedSceneScopeMode = mode.rawValue
        showScopeChoices = false
        sceneScopeMenuLocation = nil
    }

    /// A normal tap opens the selected monitor. Mode selection belongs to the
    /// deliberate double-tap/hold actions, never the ordinary reopen gesture.
    private func activateSceneScope(fromCollapsed: Bool) {
        audioInspectorOpen = false
        showFormatChoices = false
        sceneScopeFocused = true
        if fromCollapsed || sceneScopeMode == .off {
            savedSceneScopeMode = SceneScopeMode.histogram.rawValue
        }
        withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
            sceneScopeExpanded = true
        }
    }

    /// Double-tapping an open monitor switches only between the two live
    /// analyzers. It leaves the monitor open and never folds it into a circle.
    private func toggleSceneScopeMode() {
        sceneScopeFocused = true
        savedSceneScopeMode = sceneScopeMode == .waveform
            ? SceneScopeMode.histogram.rawValue
            : SceneScopeMode.waveform.rawValue
        withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
            sceneScopeExpanded = true
        }
    }

    /// While the thumb-held picker is on screen, update the monitor but keep
    /// the picker open and centered at that same thumb location. An outside
    /// tap still dismisses it through the normal transient-control path.
    private func updateSceneScopeFromPicker(_ mode: SceneScopeMode) {
        savedSceneScopeMode = mode.rawValue
    }

    /// Restores the compact scope from the notch without jumping directly to
    /// its detailed editor. A subsequent tap on the compact rectangle opens
    /// that detailed view, matching the other monitoring cards.
    private func restoreSceneScopeFromNotch() {
        if sceneScopeMode == .off {
            savedSceneScopeMode = SceneScopeMode.histogram.rawValue
        }
        withAnimation(.spring(response: 0.22, dampingFraction: 0.84)) {
            sceneScopeCollapsed = false
            sceneScopeExpanded = false
            sceneScopeFocused = true
        }
    }

    private var hasHiddenMonitoringCard: Bool {
        storageCollapsed || sceneScopeCollapsed || audioCollapsed
    }

    /// Restores the one monitor assigned to the pressed bezel segment.
    private func restoreHiddenMonitoringCard(_ target: MonitoringRevealTarget,
                                             opensDetail: Bool) {
        let restoresStorage = target == .storage
        let restoresScope = target == .scope
        let restoresAudio = target == .audio
        if restoresScope, sceneScopeCollapsed, sceneScopeMode == .off {
            savedSceneScopeMode = SceneScopeMode.histogram.rawValue
        }
        withAnimation(.spring(response: 0.22, dampingFraction: 0.84)) {
            if restoresStorage {
                storageCollapsed = false
                showFormatChoices = opensDetail
            }
            if restoresScope {
                sceneScopeCollapsed = false
                sceneScopeExpanded = opensDetail
                sceneScopeFocused = true
            }
            if restoresAudio {
                audioCollapsed = false
                audioInspectorOpen = opensDetail
            }
        }
    }

    private func completeMonitoringReveal(at y: CGFloat, target: MonitoringRevealTarget) {
        guard isMonitoringCardHidden(target), !monitoringRevealInProgress else { return }
        // Passing halfway across the recall track lands in the detailed
        // rectangle; a shorter successful pull lands in the compact one.
        let opensDetail = monitoringRawRevealProgress >= 0.5
        monitoringRevealInProgress = true
        monitoringBulgeY = y
        monitoringRevealTarget = target
        let feedback = UIImpactFeedbackGenerator(style: .light)
        feedback.prepare()
        feedback.impactOccurred()
        withAnimation(.spring(response: 0.28, dampingFraction: 0.68)) {
            monitoringBulgeAmount = 1
            monitoringRevealProgress = 1
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
            restoreHiddenMonitoringCard(target, opensDetail: opensDetail)
            // The recall circle relaxes after the card has started unfolding
            // from that same edge.
            withAnimation(.interpolatingSpring(stiffness: 280, damping: 21)) {
                monitoringBulgeAmount = 0
                monitoringRevealProgress = 0
                monitoringRawRevealProgress = 0
                floatingMonitoringBallLocation = nil
            }
            monitoringRevealInProgress = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.28) {
                monitoringRevealTarget = nil
            }
        }
    }

    /// One continuous four-band touch rail in the black bezel. The visual
    /// circles stay aligned to their cards, while these larger adjacent bands
    /// make retrieval forgiving without needing a precision hit on a circle.
    private func monitoringNotchRevealZone(storageY: CGFloat, scopeY: CGFloat,
                                           audioY: CGFloat) -> some View {
        GeometryReader { geometry in
            let bandHeight = geometry.size.height / 4
            VStack(spacing: 0) {
                // #4 — Storage
                notchRevealButton(label: "Restore storage", y: storageY,
                                  target: .storage)
                    .frame(maxWidth: .infinity)
                    .frame(height: bandHeight)
                // #3 — deliberately empty. It reserves an inert section of
                // the same continuous rail rather than creating a gap.
                Color.clear
                    .frame(maxWidth: .infinity)
                    .frame(height: bandHeight)
                    .allowsHitTesting(false)
                // #2 — Histogram / Waveform
                notchRevealButton(label: "Restore image scope", y: scopeY,
                                  target: .scope)
                    .frame(maxWidth: .infinity)
                    .frame(height: bandHeight)
                // #1 — Audio
                notchRevealButton(label: "Restore audio", y: audioY,
                                  target: .audio)
                    .frame(maxWidth: .infinity)
                    .frame(height: bandHeight)
            }
        }
    }

    private func isMonitoringCardHidden(_ target: MonitoringRevealTarget) -> Bool {
        switch target {
        case .storage: storageCollapsed
        case .scope: sceneScopeCollapsed
        case .audio: audioCollapsed
        }
    }

    private func notchRevealButton(label: String, y: CGFloat,
                                   target: MonitoringRevealTarget) -> some View {
        // A nearly transparent painted rectangle—not `Color.clear`—keeps
        // this topmost surface in SwiftUI's hit-testing tree above the live
        // camera preview. It begins on the preview-facing half of the notch.
        Rectangle().fill(.black.opacity(0.001))
        .contentShape(Rectangle())
        .allowsHitTesting(isMonitoringCardHidden(target))
        .highPriorityGesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .onChanged { gesture in
                guard isMonitoringCardHidden(target), !monitoringRevealInProgress else { return }
                monitoringBulgeY = y
                monitoringRevealTarget = target
                // The whole black band is a pickup area. Once held, the ball
                // follows the thumb anywhere in the camera screen; it is no
                // longer necessary to land a touch on its 40-point circle.
                floatingMonitoringBallLocation = gesture.location
                monitoringBulgeAmount = 1
                monitoringRawRevealProgress = 0
                monitoringRevealProgress = 0
            }
            .onEnded { gesture in
                guard !monitoringRevealInProgress else { return }
                // Lifting the ball restores the compact widget that owns
                // this band. Its home is still deterministic after release.
                completeMonitoringReveal(at: y, target: target)
            })
            .onLongPressGesture(minimumDuration: 0.35,
                                maximumDistance: .greatestFiniteMagnitude,
                                pressing: updateMonitoringBallHold,
                                perform: {})
            .simultaneousGesture(TapGesture().onEnded {
                guard isMonitoringCardHidden(target), !monitoringRevealInProgress else { return }
                completeMonitoringReveal(at: y, target: target)
            })
            .accessibilityLabel(label)
            .accessibilityHint("Swipe right to restore this hidden monitoring control")
    }

    private func parkedMonitoringNotch(y: CGFloat, ballX: CGFloat) -> some View {
        Circle()
            .fill(.black)
            .frame(width: 40, height: 40)
            // A fixed left-edge home with visible padding, so this reads as
            // an intentional ball rather than a clipped or hidden tab.
            .position(x: ballX, y: y)
            .allowsHitTesting(false)
            .transition(.scale(scale: 0.05))
    }

    private func updateMonitoringBallHold(_ pressing: Bool) {
        monitoringBallHoldToken = UUID()
        let token = monitoringBallHoldToken
        guard pressing else {
            withAnimation(.interpolatingSpring(stiffness: 320, damping: 24)) {
                monitoringBallHoldScale = 1
            }
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            guard monitoringBallHoldToken == token, monitoringRevealTarget != nil else { return }
            withAnimation(.easeInOut(duration: 0.15).repeatForever(autoreverses: true)) {
                monitoringBallHoldScale = 1.14
            }
        }
    }

    /// The only recall control: a real icon ball with a generous 56-point
    /// target. It can be tapped to restore its compact widget, or dragged
    /// across screen center to grow directly into that widget's detail view.
    private func parkedMonitoringBall(y: CGFloat, ballX: CGFloat, icon: String,
                                      target: MonitoringRevealTarget,
                                      expandAtX: CGFloat) -> some View {
        let home = CGPoint(x: ballX, y: y)
        let location = monitoringRevealTarget == target
            ? (floatingMonitoringBallLocation ?? home) : home

        return ZStack {
            Circle()
                .fill(InCamTheme.graphite.opacity(0.96))
                .glass(in: Circle(), emphasized: true)
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(InCamTheme.ivory)
        }
        .frame(width: 56, height: 56)
        .contentShape(Circle())
        .scaleEffect(monitoringBallHoldScale * monitoringBallDragScale)
        .position(location)
        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .onChanged { gesture in
                guard isMonitoringCardHidden(target) else { return }
                monitoringRevealTarget = target
                floatingMonitoringBallLocation = gesture.location
                monitoringBulgeY = y
                let span = max(1, expandAtX - home.x)
                let progress = min(1, max(0, (gesture.location.x - home.x) / span))
                // The ball visibly grows under the thumb before it becomes
                // the full rectangle at the screen-center threshold.
                monitoringBallDragScale = 1 + progress * 0.34

                // Crossing the center is an intentional, immediate request
                // for the full rectangle—not another hidden swipe threshold.
                if gesture.location.x >= expandAtX {
                    restoreHiddenMonitoringCard(target, opensDetail: true)
                    monitoringRevealTarget = nil
                    floatingMonitoringBallLocation = nil
                    monitoringBallDragScale = 1
                }
            }
            .onEnded { gesture in
                guard isMonitoringCardHidden(target) else { return }
                let travel = hypot(gesture.translation.width, gesture.translation.height)
                if travel < 6 {
                    // A normal tap brings back the source compact card.
                    restoreHiddenMonitoringCard(target, opensDetail: false)
                }
                // Any short drag that does not reach center magnetically
                // returns to this ball's padded left-edge home.
                withAnimation(.interpolatingSpring(stiffness: 320, damping: 24)) {
                    monitoringRevealTarget = nil
                    floatingMonitoringBallLocation = nil
                    monitoringBallDragScale = 1
                }
            })
        .onLongPressGesture(minimumDuration: 0.35,
                            maximumDistance: .greatestFiniteMagnitude,
                            pressing: updateMonitoringBallHold) {
            // A held ball is an explicit compact restore, avoiding a fussy
            // requirement to move before the widget is usable again.
            guard isMonitoringCardHidden(target) else { return }
            restoreHiddenMonitoringCard(target, opensDetail: false)
            monitoringRevealTarget = nil
            floatingMonitoringBallLocation = nil
            monitoringBallDragScale = 1
        }
        .accessibilityLabel("\(icon) monitor ball")
        .accessibilityHint("Tap to restore the compact widget, or drag toward screen center to expand it")
        .transition(.scale(scale: 0.05))
    }

    /// A focus target confirms the tap briefly, then fades away without
    /// changing the camera's actual focus mode or point. Any on-screen tool
    /// action also clears it immediately, keeping the composition UI clean.
    // Shows the visible focus target and schedules its UI-only disappearance without undoing focus.
    private func showFocusTarget(at point: CGPoint) {
        focusTargetDismissWorkItem?.cancel()
        focusTarget = point
        let work = DispatchWorkItem { focusTarget = nil }
        focusTargetDismissWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.25, execute: work)
    }

    // Ratio selection is no longer exposed; retain the full captured frame.
    private func updateOutputFraming() {
        guard !camera.isRecording else { return }
        camera.setOutputFraming(aspect: nil)
    }

    // Removes focus-target UI only; it intentionally leaves the lens focus where it was set.
    private func clearFocusTarget() {
        focusTargetDismissWorkItem?.cancel()
        focusTargetDismissWorkItem = nil
        focusTarget = nil
    }

    /// Separate view-builder boundary for the temporary inspector scrim. The
    /// main camera body is intentionally dense, so isolating this gesture
    /// avoids the physical-device compiler timing out while preserving its
    /// single-tap dismissal and double-tap exposure-lock behavior.
    // Defines the transparent viewfinder tap region used to dismiss temporary controls.
    private func transientControlsDismissalLayer(cameraLeft: CGFloat, cameraWidth: CGFloat, height: CGFloat,
                                                 protectedAudioRegion: CGRect?) -> some View {
        Color.black.opacity(0.001)
            .contentShape(Rectangle())
            // Keep this invisible tap catcher inside the live image. A
            // full-screen catcher can otherwise absorb dock/right-pad taps.
            .frame(width: cameraWidth, height: height)
            .position(x: cameraLeft + cameraWidth / 2, y: height / 2)
            .gesture(SpatialTapGesture(count: 2).exclusively(before: SpatialTapGesture()).onEnded { value in
                switch value {
                case .first(let tap):
                    guard tap.location.x >= cameraLeft, tap.location.x <= cameraLeft + cameraWidth else { return }
                    guard protectedAudioRegion?.contains(tap.location) != true else { return }
                    openExposure(at: CGPoint(x: (tap.location.x - cameraLeft) / cameraWidth, y: tap.location.y / height))
                case .second(let tap):
                    guard protectedAudioRegion?.contains(tap.location) != true else { return }
                    dismissTransientControls()
                }
            })
            .accessibilityLabel("Dismiss adjustment")
            .accessibilityIdentifier("controls.dismissOutside")
    }

    private var previewFocusModes: some View {
        HStack(spacing: 3) {
            Text(camera.focusAuto ? "AF" : "MF")
            if !camera.focusAuto {
                Image(systemName: "arrow.up.and.down")
                    .font(.system(size: 8, weight: .bold))
            }
        }
        .font(.system(size: 11, weight: .semibold))
        .foregroundStyle(.yellow)
        .frame(width: 64, height: 34)
        .background(Color.yellow.opacity(camera.focusAuto ? 0.12 : 0.19), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .glass(in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .scaleEffect(focusControlPressed ? 0.92 : 1)
        .animation(.spring(response: 0.20, dampingFraction: 0.72), value: focusControlPressed)
        .animation(.easeInOut(duration: 0.18), value: camera.focusAuto)
        .onTapGesture {
            if focusHoldRecognized {
                focusHoldRecognized = false
                return
            }
            dismissAdjustment()
            colorDockExpanded = false
            cameraColorProfilesOpen = false
            focusTarget = nil
            // A normal tap changes the focus mode only. Manual focus stays
            // clean until the user deliberately holds MF for its ruler.
            if camera.focusAuto {
                camera.setFocus(auto: false, position: camera.focusPosition)
            } else {
                camera.setFocus(auto: true)
                focusInspector = false
            }
        }
        .onLongPressGesture(minimumDuration: 0.45, maximumDistance: 120, pressing: { isPressing in
            focusControlPressed = isPressing
            // The panel appears after a responsive hold and
            // follows the finger: lifting closes it immediately, even while
            // recording. This is intentionally not a full-screen sheet.
            guard !isPressing, focusInspector else { return }
            withAnimation(.easeOut(duration: 0.12)) { focusInspector = false }
        }, perform: {
            guard !camera.focusAuto else { return }
            focusHoldRecognized = true
            let feedback = UIImpactFeedbackGenerator(style: .medium)
            feedback.prepare()
            feedback.impactOccurred()
            withAnimation(.spring(response: 0.28, dampingFraction: 0.78)) {
                focusInspector = true
            }
        })
        // Once the hold has opened MF, the same finger scrolls the ruler.
        // This mirrors the mousepad-style dial: ticks travel beneath the
        // fixed marker without asking the user to lift and touch a new view.
        .simultaneousGesture(DragGesture(minimumDistance: 0)
            .onChanged { drag in
                guard focusInspector, !camera.focusAuto else { return }
                if focusHoldDragStart == nil {
                    focusHoldDragStart = Double(camera.focusPosition)
                }
                guard let start = focusHoldDragStart else { return }
                let raw = start + Double(drag.translation.height) / 110
                camera.setFocus(auto: false, position: Float(min(1, max(0, raw))))
            }
            .onEnded { _ in
                focusHoldDragStart = nil
            })
        .accessibilityLabel("Focus mode")
        .accessibilityValue(camera.focusAuto ? "AF" : "MF")
        .accessibilityHint(camera.focusAuto
            ? "Tap to lock manual focus"
            : "Tap for continuous autofocus. Hold to adjust manual focus while recording")
        .accessibilityIdentifier("focus.toggle")
    }

    // Locks/repositions AE at the tapped preview point and opens the compact exposure target UI.
    private func openExposure(at point: CGPoint, devicePoint: CGPoint? = nil) {
        exposureTarget = CGPoint(x: min(1, max(0, point.x)), y: min(1, max(0, point.y)))
        focusTarget = exposureTarget
        dismissAdjustment()
        colorDockExpanded = false
        camera.lockExposure(at: devicePoint)
    }

    /// A completed target drag changes exposure one step, then settles its
    /// continuously-scaled 0.8×...1.5× feedback square back to neutral.
    // Steps the active AE-lock target by the defined EV increment and keeps its UI synchronized.
    private func adjustExposureTarget(increase: Bool) {
        camera.adjustExposureBias(by: increase ? 0.3 : -0.3)
        withAnimation(.spring(response: 0.30, dampingFraction: 0.72)) {
            exposureTargetPulse = 1
        }
    }

    private var modeToggle: some View {
        Group {
            if photoEnabled {
                Button { camera.toggleMode(); expandedDock = nil } label: {
                    Text(camera.mode == .video ? "V" : "P")
                        .font(.system(size: 10, weight: .bold, design: .rounded))
                        .frame(width: 52, height: 36)
                        .glass(in: Capsule(), emphasized: true)
                }
                .disabled(camera.isRecording)
                .opacity(camera.isRecording ? 0.45 : 1)
                .accessibilityLabel("Capture mode")
                .accessibilityValue(camera.mode == .video ? "Video" : "Photo")
                .accessibilityIdentifier("camera.mode")
            }
        }
        .buttonStyle(PressScaleStyle())
    }

    private var settingsButton: some View {
        Button {
            guard AppFeatureAvailability.settings else { return }
            dismissAdjustment()
            clearFocusTarget()
            showSettings = true
        } label: {
            Image(systemName: "gearshape.fill")
                .font(.system(size: 17, weight: .medium))
                .frame(width: 52, height: 52)
                .glass(in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(PressScaleStyle())
        .accessibilityLabel("Settings")
        .accessibilityIdentifier("settings.open")
    }

    /// Gallery remains lower in the fixed right column with the same compact
    /// target and edge padding as Settings at the top-right of that surface.
    private var rightColumnUtilities: some View {
        Group {
            if AppFeatureAvailability.gallery {
                Button { openGalleryOrStopRecording() } label: {
                    Image(systemName: "photo.on.rectangle")
                        .font(.system(size: 16, weight: .medium))
                        .frame(width: 52, height: 52)
                        .glass(in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .accessibilityLabel("Saved photos and videos")
                .accessibilityIdentifier("gallery.open")
                .buttonStyle(PressScaleStyle())
            }
        }
    }

    private var modeAndSettings: some View {
        HStack(spacing: 8) {
            modeToggle

            if AppFeatureAvailability.gallery {
                Button { openGalleryOrStopRecording() } label: {
                    Image(systemName: "photo.on.rectangle")
                        .font(.system(size: 14)).frame(width: 38, height: 36)
                        .glass(in: Capsule())
                }.accessibilityLabel("Saved photos and videos")
            }

            if AppFeatureAvailability.settings {
                Button { dismissAdjustment(); clearFocusTarget(); showSettings = true } label: {
                    Image(systemName: "gearshape.fill")
                        .font(.system(size: 15))
                        .frame(width: 38, height: 36)
                        .glass(in: Capsule())
                }
                .accessibilityLabel("Settings")
            }
        }
        .buttonStyle(PressScaleStyle())
    }

    /// Gallery is also a deliberate stop-recording target. This avoids opening
    /// an empty gallery while MovieFileOutput is still finalizing the clip.
    // Opens Gallery when idle, or stops an in-progress recording instead of hiding capture controls.
    private func openGalleryOrStopRecording() {
        if camera.isRecording {
            camera.capture()
        } else if AppFeatureAvailability.gallery {
            showGallery = true
        }
    }

    /// A preview pinch never moves Record. It only borrows that fixed control
    /// slot for the existing zoom ruler, then restores the original +/- rocker
    /// shortly after the gesture finishes.
    // Converts live pinch scale into lens zoom, temporarily replacing Record with the zoom ruler.
    private func handlePreviewPinchZoom(scale: CGFloat, finished: Bool) {
        previewZoomDismissWorkItem?.cancel()
        if previewZoomOrigin == nil {
            previewZoomOrigin = camera.zoom
            previewZoomRulerVisible = true
            dismissAdjustment()
            colorDockExpanded = false
        }
        if let origin = previewZoomOrigin {
            camera.setZoom(origin * scale)
        }
        guard finished else { return }
        previewZoomOrigin = nil
        camera.stopZoomRamp()
        let work = DispatchWorkItem { previewZoomRulerVisible = false }
        previewZoomDismissWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.65, execute: work)
    }

    // Restores the normal Record layout after pinch zoom and stops any ongoing zoom ramp.
    private func hidePreviewZoomRuler() {
        previewZoomDismissWorkItem?.cancel()
        previewZoomOrigin = nil
        previewZoomRulerVisible = false
        camera.stopZoomRamp()
    }

    /// The camera is released for app backgrounding and when this screen goes
    /// away, but stays warm while an idle person opens InCam's own Settings or
    /// Gallery. That avoids reacquiring the lens every time an internal panel
    /// closes. Opening Settings during an active recording preserves the
    /// previous stop-on-navigation behavior rather than changing movie capture
    /// semantics without an explicit recording workflow.
    private func updateCameraActivity() {
        let settingsVisible = AppFeatureAvailability.settings && showSettings
        let galleryVisible = AppFeatureAvailability.gallery && showGallery
        let cameraVisible = !settingsVisible && !galleryVisible
        let keepWarmForInternalPanel = !camera.isRecording && (settingsVisible || galleryVisible)
        if scenePhase == .active && (cameraVisible || keepWarmForInternalPanel) {
            camera.start()
        } else {
            camera.stop()
        }
    }

    private var portraitCaptureCluster: some View {
        HStack {
            Spacer()
            HStack(spacing: 12) {
                CaptureButton()
                CaptureAccessory(onZoomBegin: { expandedDock = nil })
            }
        }
        .frame(height: 184)
    }

    // Chooses the portrait or landscape arrangement for capture, dock and shortcut controls.
    private func bottomControls(isPortrait: Bool) -> some View {
        ZStack(alignment: .bottom) {
            if isPortrait && controlLayout == .dock && expandedDock != nil && expandedDock != .zoom {
                CameraDock(expanded: $expandedDock, page: $controlPage, showsPanel: controlLayout == .dock)
                    .frame(maxWidth: expandedDock == nil ? 110 : (isPortrait ? 356 : 420))
                    .frame(maxWidth: .infinity)
                    .zIndex(openShortcutSide == nil ? 1 : 0)
            }

            if !isPortrait {
            HStack {
                if preferences.showCustom1 && hasActiveShortcut(shortcuts.c1) {
                ShortcutArc(side: .leading, name: shortcuts.c1Name, actions: shortcuts.c1, openSide: $openShortcutSide, onSelect: activateShortcut)
                    .offset(x: isPortrait ? -6 : -10, y: 12)
                }
                Spacer()
                if preferences.showCustom2 && hasActiveShortcut(shortcuts.c2) {
                ShortcutArc(side: .trailing, name: shortcuts.c2Name, actions: shortcuts.c2, openSide: $openShortcutSide, onSelect: activateShortcut)
                    .offset(x: isPortrait ? 6 : 10, y: 12)
                }
            }
            .allowsHitTesting(expandedDock == nil)
            .onChange(of: openShortcutSide) { _, newSide in
                if let newSide, let current = shortcutAdjustment, current.side != newSide {
                    shortcutAdjustment = nil
                }
            }
            } else {
                HStack {
                    if preferences.showCustom1 && hasActiveShortcut(shortcuts.c1) { portraitShortcut(.leading) }
                    Spacer()
                    if preferences.showCustom2 && hasActiveShortcut(shortcuts.c2) { portraitShortcut(.trailing) }
                }
                .offset(y: -62)
                .allowsHitTesting(expandedDock == nil)
            }

            if !isPortrait, let shortcutAdjustment {
                ShortcutAdjustmentRail(
                    selection: shortcutAdjustment,
                    grid: $grid,
                    gridDensity: $gridDensity,
                    onClose: { self.shortcutAdjustment = nil })
                    .frame(
                        maxWidth: .infinity,
                        alignment: shortcutAdjustment.side == .leading ? .leading : .trailing)
                    .padding(
                        shortcutAdjustment.side == .leading ? .leading : .trailing,
                        34 + CGFloat(shortcutAdjustment.index) * 24)
                    .offset(y: -88 - CGFloat(3 - shortcutAdjustment.index) * 23)
                    .transition(.scale(scale: 0.9).combined(with: .opacity))
            }
        }
        .frame(height: isPortrait && controlLayout == .dock && expandedDock != nil && expandedDock != .zoom ? (preferences.showQuickRow ? 216 : 172) : 76, alignment: .bottom)
    }

    // Creates a portrait-safe shortcut arc anchored to the requested screen side.
    private func hasActiveShortcut(_ actions: [ShortcutAction]) -> Bool {
        actions.contains { action in
            action != .unassigned && ![.aspectRatio, .grid, .level].contains(action)
        }
    }

    private func portraitShortcut(_ side: ShortcutSide) -> some View {
        let actions = (side == .leading ? shortcuts.c1 : shortcuts.c2).enumerated().filter { $0.element != .unassigned }
        let name = side == .leading ? shortcuts.c1Name : shortcuts.c2Name
        return Menu {
            ForEach(actions, id: \.offset) { entry in
                Button(entry.element.rawValue) { activateShortcut(entry.element, index: entry.offset, side: side) }
            }
            if actions.isEmpty, AppFeatureAvailability.settings {
                Button("Assign in Settings") { showSettings = true }
            } else if actions.isEmpty {
                Text("No shortcut assigned")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }
        } label: {
            Text(actions.count == 1 ? actions[0].element.rawValue : name)
                .font(.system(size: 11, weight: .semibold))
                .padding(.horizontal, 14).frame(height: 44)
                .glass(in: Capsule())
        }
    }

    // Dispatches a selected shortcut to the matching camera or presentation action.
    private func activateShortcut(_ action: ShortcutAction, index: Int, side: ShortcutSide) {
        let supportsRail: Bool
        switch action {
        case .unassigned: supportsRail = false
        case .aspectRatio, .grid, .level:
            // Ratio, Grid, and Level are automatic overlays. Old shortcut
            // assignments remain inert instead of resurfacing hidden choices.
            supportsRail = false
        case .whiteBalance, .shutter, .iso:
            let item: DockItem = action == .whiteBalance ? .whiteBalance : (action == .iso ? .iso : .shutter)
            controlPage = CameraControlPage(item)
            expandedDock = item
            supportsRail = false
        case .cameraColor:
            controlPage = .cameraColor
            expandedDock = .cameraColor
            supportsRail = false
        case .focus, .exposureCompensation:
            supportsRail = false
        }
        if orientation.interfaceOrientation.isPortrait {
            shortcutAdjustment = nil
            return
        }
        withAnimation(.spring(response: 0.25, dampingFraction: 0.86)) {
            shortcutAdjustment = supportsRail
                ? ShortcutAdjustment(action: action, index: index, side: side)
                : nil
        }
    }

    // Formats a recording duration as HH:MM:SS:FF using the active frame rate.
    private func format(_ interval: TimeInterval) -> String {
        let framesPerSecond = max(1, camera.frameRate)
        let totalFrames = max(0, Int((interval * Double(framesPerSecond)).rounded(.down)))
        let totalSeconds = totalFrames / framesPerSecond
        let frames = totalFrames % framesPerSecond
        let hours = totalSeconds / 3_600
        let minutes = (totalSeconds % 3_600) / 60
        let seconds = totalSeconds % 60
        return String(format: "%02d:%02d:%02d:%02d", hours, minutes, seconds, frames)
    }
}
/// Camera Control / supported hardware capture events are routed through the
/// same capture path as the red button. Unsupported iPhones keep the regular
/// on-screen controls without a fallback gesture that could steal volume keys.
private struct PhysicalCaptureEventModifier: ViewModifier {
    let enabled: Bool
    let capture: () -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.onCameraCaptureEvent(isEnabled: enabled) { event in
                if event.phase == .ended { capture() }
            }
        } else {
            content
        }
    }
}

/// Keeps the floating inspector clear of the capture/zoom cluster and top bar.
/// Relative placement survives rotation; the handle alone owns the move gesture.
private struct FloatingCameraControls: View {
    @EnvironmentObject private var preferences: CameraScreenPreferences
    @Binding var expanded: DockItem?
    @Binding var page: CameraControlPage
    let viewport: CGSize
    let safeArea: EdgeInsets
    @State private var placement = CGPoint(x: 0.88, y: 1)
    @State private var dragOrigin: CGPoint?

    var body: some View {
        let portrait = viewport.height > viewport.width
        let left = max(12, safeArea.leading + 8)
        let right = max(12, safeArea.trailing + 8) + (portrait ? 0 : 94)
        let width = min(356, max(260, viewport.width - left - right))
        let height: CGFloat = preferences.showQuickRow ? 228 : 184
        let top = max(12, safeArea.top) + (portrait ? 96 : 48)
        let bottom = viewport.height - max(12, safeArea.bottom) - (portrait ? 220 : 24)
        let travelX = max(0, viewport.width - left - right - width)
        let travelY = max(0, bottom - top - height)
        let x = left + travelX * placement.x
        let y = top + travelY * placement.y

        VStack(spacing: 0) {
            Capsule().fill(.white.opacity(0.38)).frame(width: 32, height: 3)
                .frame(maxWidth: .infinity).frame(height: 24)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 3)
                    .onChanged { value in
                        if dragOrigin == nil { dragOrigin = placement }
                        guard let origin = dragOrigin else { return }
                        placement = CGPoint(
                            x: min(1, max(0, origin.x + value.translation.width / max(1, travelX))),
                            y: min(1, max(0, origin.y + value.translation.height / max(1, travelY))))
                    }
                    .onEnded { _ in dragOrigin = nil })
                .onTapGesture(count: 2) { placement = CGPoint(x: 0.88, y: 1) }
                .accessibilityLabel("Move control box")
                .accessibilityIdentifier("controls.dragHandle")
                .accessibilityHint("Drag to move; double tap to reset position")
            CameraDock(expanded: $expanded, page: $page, floating: true)
        }
        .frame(width: width, height: height)
        .background(.ultraThinMaterial)
        .background(InCamTheme.graphite.opacity(0.86))
        .clipShape(RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(.white.opacity(0.16), lineWidth: 0.7))
        .shadow(color: .black.opacity(0.35), radius: 18, y: 6)
        .position(x: x + width / 2, y: y + height / 2)
    }
}

private struct ShortcutAdjustment: Equatable {
    let action: ShortcutAction
    let index: Int
    let side: ShortcutSide
}

/// A compact ruler that follows the selected C1/C2 sector instead of opening
/// at a fixed screen location.
private struct ShortcutAdjustmentRail: View {
    @EnvironmentObject private var camera: CameraController
    let selection: ShortcutAdjustment
    @Binding var grid: GridMode
    @Binding var gridDensity: Int
    let onClose: () -> Void
    @State private var whiteBalanceAxis: WhiteBalanceAxis? = .temperature

    @ViewBuilder
    var body: some View {
        if selection.action == .whiteBalance {
            whiteBalanceControl
        } else if selection.action == .grid {
            gridControl
        } else {
            standardControl
        }
    }

    private var gridControl: some View {
        VStack(spacing: 6) {
            HStack {
                Text("GRID DESIGN")
                    .font(.system(size: 9, weight: .bold, design: .rounded))
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 8, weight: .bold))
                        .frame(width: 24, height: 24)
                        .glass(in: Circle())
                }
                .buttonStyle(PressScaleStyle())
            }
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 5) {
                ForEach([GridMode.thirds, .golden, .diagonals], id: \.self) { option in
                    Button { grid = option } label: {
                        Text(gridTitle(option))
                            .font(.system(size: 8, weight: .bold, design: .rounded))
                            .foregroundStyle(InCamTheme.ivory)
                            .frame(maxWidth: .infinity, minHeight: 27)
                            .glass(in: RoundedRectangle(cornerRadius: 7), emphasized: grid == option)
                    }
                    .buttonStyle(PressScaleStyle())
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(width: 218, height: 105)
        .glass(in: RoundedRectangle(cornerRadius: 20), emphasized: true)
        .modifier(ShortcutLeader(side: selection.side))
    }

    private func gridTitle(_ mode: GridMode) -> String {
        switch mode {
        case .off: return "OFF"
        case .thirds: return "RULE OF THIRDS"
        case .golden: return "GOLDEN RATIO"
        case .spiral: return "GOLDEN SPIRAL"
        case .diagonals: return "DIAGONAL"
        }
    }

    private var standardControl: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 5) {
                    Text(title)
                        .font(.system(size: 9, weight: .bold, design: .rounded))
                    Text(valueLabel)
                        .font(.system(size: 9, weight: .semibold, design: .rounded))
                        .foregroundStyle(InCamTheme.ivory.opacity(0.65))
                }
                AdjustmentLine(value: valueBinding, range: valueRange, steps: steps, width: 136)
            }
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .frame(width: 28, height: 28)
                    .glass(in: Circle())
            }
            .buttonStyle(PressScaleStyle())
        }
        .padding(.leading, 13)
        .padding(.trailing, 8)
        .frame(width: 198, height: 60)
        .glass(in: Capsule(), emphasized: true)
        .modifier(ShortcutLeader(side: selection.side))
    }

    private var whiteBalanceControl: some View {
        VStack(spacing: 5) {
            HStack(spacing: 6) {
                Text("WHITE BALANCE")
                    .font(.system(size: 9, weight: .bold, design: .rounded))
                Spacer(minLength: 2)
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 8, weight: .bold))
                        .frame(width: 24, height: 24)
                        .glass(in: Circle())
                }
                .buttonStyle(PressScaleStyle())
            }

            HStack(spacing: 6) {
                axisButton(.temperature, title: "WHITE BALANCE")
                axisButton(.tint, title: "TINT")
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 12)
                    .onEnded { gesture in
                        whiteBalanceAxis = gesture.translation.width < 0 ? .tint : .temperature
                    }
            )

            if let whiteBalanceAxis {
                HStack(spacing: 6) {
                    Text(whiteBalanceAxis == .temperature
                         ? "\(Int(camera.temperature)) K"
                         : "TINT \(Int(camera.tint))")
                        .font(.system(size: 8, weight: .semibold, design: .rounded))
                        .frame(width: 52, alignment: .leading)
                    AdjustmentLine(
                        value: whiteBalanceAxis == .temperature ? temperatureBinding : tintBinding,
                        range: whiteBalanceAxis == .temperature ? 2_000...10_000 : -100...100,
                        steps: 11,
                        width: 126)
                }
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 7)
        .frame(width: 218, height: whiteBalanceAxis == nil ? 70 : 96)
        .glass(in: RoundedRectangle(cornerRadius: 22), emphasized: true)
        .modifier(ShortcutLeader(side: selection.side))
        .animation(.spring(response: 0.24, dampingFraction: 0.86), value: whiteBalanceAxis)
    }

    private func axisButton(_ axis: WhiteBalanceAxis, title: String) -> some View {
        Button {
            whiteBalanceAxis = axis
        } label: {
            Text(title)
                .font(.system(size: 8, weight: .bold, design: .rounded))
                .foregroundStyle(InCamTheme.ivory)
                .frame(maxWidth: .infinity, minHeight: 27)
                .glass(in: RoundedRectangle(cornerRadius: 7), emphasized: whiteBalanceAxis == axis)
        }
        .buttonStyle(PressScaleStyle())
    }

    private var temperatureBinding: Binding<Double> {
        Binding(
            get: { Double(camera.temperature) },
            set: { camera.setTemperature(Float($0)) })
    }

    private var tintBinding: Binding<Double> {
        Binding(
            get: { Double(camera.tint) },
            set: { camera.setTint(Float($0)) })
    }

    private enum WhiteBalanceAxis {
        case temperature
        case tint
    }
}

private struct ShortcutLeader: ViewModifier {
    let side: ShortcutSide

    func body(content: Content) -> some View {
        content
        .overlay(alignment: side == .leading ? .bottomLeading : .bottomTrailing) {
            Path { path in
                path.move(to: CGPoint(x: 0, y: 0))
                path.addLine(to: CGPoint(x: side == .leading ? 18 : -18, y: 22))
            }
            .stroke(InCamTheme.ivory.opacity(0.62), lineWidth: 1)
            .frame(width: 18, height: 22)
            .offset(x: side == .leading ? 18 : -18, y: 18)
            .allowsHitTesting(false)
        }
    }
}

private extension ShortcutAdjustmentRail {
    var title: String {
        switch selection.action {
        case .whiteBalance: return "WHITE BALANCE"
        case .shutter: return "SHUTTER"
        case .iso: return "ISO"
        case .grid: return "GRID SIZE"
        default: return selection.action.rawValue.uppercased()
        }
    }

    var valueLabel: String {
        switch selection.action {
        case .whiteBalance: return "\(Int(camera.temperature)) K"
        case .shutter: return "1/\(max(1, Int(pow(2, shutterStops).rounded())))"
        case .iso: return "\(Int(camera.iso))"
        case .grid: return "\(gridDensity) × \(gridDensity)"
        default: return ""
        }
    }

    var valueRange: ClosedRange<Double> {
        switch selection.action {
        case .whiteBalance: return 2_000...10_000
        case .shutter:
            let range = camera.capabilities.manualExposureRange
            return -log2(range.upperBound)...(-log2(range.lowerBound))
        case .iso: return Double(camera.capabilities.minISO)...Double(camera.capabilities.maxISO)
        case .grid: return 2...6
        default: return 0...1
        }
    }

    var steps: Int {
        switch selection.action {
        case .grid: return 5
        default: return 11
        }
    }

    var shutterStops: Double {
        -log2(max(0.00001, camera.exposureSeconds))
    }

    var valueBinding: Binding<Double> {
        switch selection.action {
        case .whiteBalance:
            return Binding(
                get: { Double(camera.temperature) },
                set: { camera.setTemperature(Float($0)) })
        case .shutter:
            return Binding(
                get: { shutterStops },
                set: { camera.setExposure(pow(2, -$0)) })
        case .iso:
            return Binding(
                get: { Double(camera.iso) },
                set: { camera.setISO(Float($0)) })
        case .grid:
            return Binding(
                get: { Double(gridDensity) },
                set: {
                    gridDensity = min(6, max(2, Int($0.rounded())))
                    if grid == .off { grid = .thirds }
                })
        default:
            return .constant(0)
        }
    }
}

private struct AdjustmentLine: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    let steps: Int
    var width: CGFloat = 136

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.22)).frame(height: 1)
                HStack(spacing: 0) {
                    ForEach(0..<max(2, steps), id: \.self) { index in
                        Capsule()
                            .fill(.white.opacity(0.42))
                            .frame(width: 1, height: index.isMultiple(of: 2) ? 11 : 7)
                        if index < max(2, steps) - 1 { Spacer(minLength: 0) }
                    }
                }
                Capsule()
                    .fill(InCamTheme.ivory)
                    .frame(width: 3, height: 22)
                    .offset(x: thumbOffset(width: proxy.size.width) - 1.5)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        let fraction = min(1, max(0, gesture.location.x / max(1, proxy.size.width)))
                        let raw = range.lowerBound + Double(fraction) * (range.upperBound - range.lowerBound)
                        let interval = (range.upperBound - range.lowerBound) / Double(max(1, steps - 1))
                        value = (raw / interval).rounded() * interval
                    }
            )
        }
        .frame(width: width, height: 24)
    }

    private func thumbOffset(width: CGFloat) -> CGFloat {
        guard range.upperBound > range.lowerBound else { return 0 }
        let fraction = (value - range.lowerBound) / (range.upperBound - range.lowerBound)
        return width * CGFloat(min(1, max(0, fraction)))
    }
}

private struct LandscapeCaptureCluster: View {
    @EnvironmentObject private var camera: CameraController
    let onZoomBegin: () -> Void

    var body: some View {
        Group {
            if camera.mode == .video {
                // The red Record control is the geometric center of the
                // charcoal capture rectangle. Plus and minus are the visible
                // zoom affordances immediately above and below the record
                // target; camera flip is a separate full-size rail accessory.
                CamcorderCaptureRocker(onZoomBegin: onZoomBegin)
                .frame(width: 88, height: 260)
            } else {
                ZStack {
                    CaptureButton(size: 70)
                    CaptureAccessory(compact: true, onZoomBegin: onZoomBegin)
                        .offset(y: 76)
                }
                .frame(width: 88, height: 260)
            }
        }
        .frame(width: 88, height: 260)
    }
}

/// The record column's direct front/rear switch. The icon deliberately shows
/// only the two rotating arrows, without the camera glyph used by the old rail.
private struct CameraFlipControl: View {
    @EnvironmentObject private var camera: CameraController
    var diameter: CGFloat = 32

    var body: some View {
        Button { camera.toggleCameraPosition() } label: {
            ZStack {
                Circle()
                    .fill(InCamTheme.ivory.opacity(0.13))
                Circle()
                    .stroke(InCamTheme.ivory.opacity(0.16), lineWidth: 1)
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: diameter * 0.48, weight: .semibold))
                    .foregroundStyle(InCamTheme.ivory.opacity(0.68))
            }
            .frame(width: diameter, height: diameter)
        }
        .buttonStyle(PressScaleStyle())
        .disabled(camera.isRecording)
        .opacity(camera.isRecording ? 0.45 : 1)
        .accessibilityLabel("Switch camera")
        .accessibilityValue(camera.isFrontCamera ? "Front camera" : "Rear camera")
        .accessibilityHint("Switches between the front and rear cameras")
        .accessibilityIdentifier("camera.switch")
    }
}

/// A drag takes ownership from the record tap until release. The target never moves.
private struct CamcorderCaptureRocker: View {
    @EnvironmentObject private var camera: CameraController
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @GestureState private var zooming = false
    @State private var startZoom: CGFloat?
    @GestureState private var slowPressActive = false
    @State private var slowZoomTask: Task<Void, Never>?
    var showsCapture = true
    let onZoomBegin: () -> Void

    var body: some View {
        VStack(spacing: 2) {
            zoomStep("plus", amount: 0.1)
            if showsCapture {
                CaptureButton(size: 70)
                    .disabled(zooming)
                    .opacity(zooming ? 0.28 : 1)
                    .overlay {
                        if zooming {
                            Text(String(format: "%.1f×", camera.zoom))
                                .font(.system(size: 17, weight: .semibold, design: .rounded))
                                .monospacedDigit().foregroundStyle(.yellow)
                                .allowsHitTesting(false)
                        }
                    }
            } else {
                Text(String(format: "%.1f×", camera.zoom))
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(InCamTheme.ivory.opacity(0.8))
                    .frame(width: 48, height: 20)
            }
            zoomStep("minus", amount: -0.1)
        }
        .frame(width: 76)
        .contentShape(Capsule())
        .highPriorityGesture(DragGesture(minimumDistance: 8, coordinateSpace: .global)
            .updating($zooming) { _, active, _ in active = true }
            .onChanged { gesture in
                if startZoom == nil { stopSlowZoom(); startZoom = camera.zoom; onZoomBegin() }
                camera.setZoomVelocity(Double(min(1, max(-1, -gesture.translation.height / 70))))
            }
            .onEnded { _ in stopZoom() })
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: zooming)
        .onChange(of: zooming) { _, active in if !active { stopZoom() } }
        .onChange(of: slowPressActive) { _, active in if !active { stopSlowZoom() } }
        .onChange(of: scenePhase) { _, phase in if phase != .active { stopZoom() } }
        .onDisappear { stopZoom() }
        .accessibilityIdentifier("zoom.recordRocker")
    }

    private func zoomStep(_ symbol: String, amount: CGFloat) -> some View {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 30, height: 30)
                .glass(in: Circle())
                .frame(width: 64, height: 44)
                // Keep the slow +/- affordances legible without competing
                // with Record; they become even quieter while operating.
                .opacity((zooming || slowPressActive) ? 1 : 0.36)
                .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0)
            .updating($slowPressActive) { _, active, _ in active = true }
            .onChanged { _ in
                guard slowZoomTask == nil else { return }
                onZoomBegin()
                camera.stopZoomRamp()
                camera.setZoom(camera.zoom + amount)
                slowZoomTask = Task { @MainActor in
                    while !Task.isCancelled {
                        do { try await Task.sleep(nanoseconds: 1_000_000_000) }
                        catch { return }
                        guard !Task.isCancelled else { return }
                        camera.setZoom(camera.zoom + amount)
                    }
                }
            }
            .onEnded { _ in stopSlowZoom() })
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { onZoomBegin(); camera.setZoom(camera.zoom + amount) }
        .accessibilityLabel(amount > 0 ? "Zoom in" : "Zoom out")
        .accessibilityValue(String(format: "%.1f×", camera.zoom))
        .accessibilityHint("Tap for 0.1 times zoom. Hold to repeat once per second; release to stop.")
        .accessibilityIdentifier("zoom.\(symbol)")
    }

    private func stopZoom() {
        stopSlowZoom()
        camera.stopZoomRamp()
        startZoom = nil
    }

    private func stopSlowZoom() {
        slowZoomTask?.cancel()
        slowZoomTask = nil
    }
}

/// Video zoom and photo lens selection occupy the same fixed accessory slot.
private struct CaptureAccessory: View {
    @EnvironmentObject private var camera: CameraController
    var compact = false
    let onZoomBegin: () -> Void

    var body: some View {
        Group {
            if camera.mode == .video {
                TouchZoomControl(compact: compact, onBegin: onZoomBegin)
            } else {
                LensSwitcher()
            }
        }
        .frame(width: compact ? 44 : 60, height: compact ? 44 : 164)
    }
}

private struct LensSwitcher: View {
    @EnvironmentObject private var camera: CameraController

    private var selectedLens: CameraLensOption? {
        camera.lenses.first { $0.id == camera.selectedLensID }
    }

    var body: some View {
        Button { cycleLens() } label: {
                VStack(spacing: 1) {
                    Text(selectedLens?.equivalentMillimeters.map { "\(selectedLens?.isPreview == true ? "" : "≈")\($0)" } ?? "Lens")
                        .font(.system(size: 11, weight: .semibold))
                    if selectedLens?.equivalentMillimeters != nil { Text("mm").font(.system(size: 8)) }
                }
                .foregroundStyle(.yellow)
                .frame(width: 44, height: 44)
                .background(.yellow.opacity(0.12), in: Circle())
                .glass(in: Circle(), emphasized: true)
            }
            .accessibilityLabel("Camera lens")
            .accessibilityValue(selectedLens?.millimeterLabel ?? "Unavailable")
            .accessibilityHint("Tap to cycle to the next available lens")
            .accessibilityIdentifier("lens.choose")
        .buttonStyle(.plain)
        .disabled(camera.isRecording || camera.lenses.isEmpty)
        .opacity(camera.isRecording ? 0.5 : 1)
    }

    /// Photo mode uses one stable circular lens control; each tap advances the
    /// mm label and switches the physical lens instead of opening a chooser.
    private func cycleLens() {
        guard !camera.lenses.isEmpty else { return }
        let index = camera.lenses.firstIndex { $0.id == camera.selectedLensID } ?? -1
        let next = camera.lenses[(index + 1) % camera.lenses.count]
        camera.selectLens(next.id)
    }
}

private struct ZoomLauncher: View {
    @EnvironmentObject private var camera: CameraController
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(String(format: "%.1f×", camera.zoom))
                .font(.system(size: 12, weight: .semibold))
                .monospacedDigit()
                .frame(width: 64, height: 36)
                .glass(in: Capsule())
        }
        .accessibilityLabel("Zoom controls")
        .accessibilityIdentifier("zoom.open")
    }
}

/// A transient, Apple-style manual-focus aid. It appears only for the active
/// one-second press on MF, leaves the viewfinder and Record control exposed,
/// and adjusts the same hardware lens position used during recording.
private struct ManualFocusHoldControl: View {
    @Binding var position: Double

    var body: some View {
        VStack(spacing: 4) {
            Text("FOCUS")
                .font(.system(size: 9, weight: .semibold, design: .rounded))
                .foregroundStyle(InCamTheme.ivory.opacity(0.82))
            Text("FAR")
                .font(.system(size: 7, weight: .medium, design: .rounded))
                .foregroundStyle(InCamTheme.ivory.opacity(0.56))
            PrecisionRuler(value: $position, range: 0...1, step: 0.02,
                           verticalHeight: 92, showsValue: false) { _ in "Manual focus" }
                .environment(\.verticalCameraRuler, true)
                .accessibilityIdentifier("focus.manualRuler")
            Text("NEAR")
                .font(.system(size: 7, weight: .medium, design: .rounded))
                .foregroundStyle(InCamTheme.ivory.opacity(0.56))
        }
        .frame(width: 56)
        .padding(.vertical, 8)
        .background(.black.opacity(0.46), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .glass(in: RoundedRectangle(cornerRadius: 14, style: .continuous), emphasized: true)
        .shadow(color: .black.opacity(0.4), radius: 6, y: 2)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Manual focus")
    }
}

/// The readable capture card that anchors the monitoring HUD. Its collapsed
/// state reports the active format; a tap opens only device-supported choices
/// rather than promising modes the active camera cannot use.
private struct CaptureInfoCard: View {
    @EnvironmentObject private var camera: CameraController
    @Binding var isExpanded: Bool
    @Binding var isCollapsed: Bool
    /// While tucked away, this is driven directly by the left-bezel swipe.
    /// It deliberately has no animation modifier: the card must match the
    /// thumb one-for-one until the release spring takes over.
    let revealProgress: CGFloat
    let onOpen: () -> Void
    private let hideThreshold: CGFloat = 58
    @State private var dragOffset: CGSize = .zero
    @State private var isFoldingIntoCircle = false
    @State private var holdNudge: CGFloat = 0
    @State private var holdToken = UUID()

    private var freeStorageText: String {
        let values = try? FileManager.default.attributesOfFileSystem(forPath: NSHomeDirectory())
        guard let free = values?[.systemFreeSize] as? NSNumber else { return "—" }
        return ByteCountFormatter.string(fromByteCount: free.int64Value, countStyle: .file)
    }

    /// A format-aware estimate. The card makes it explicit that changing
    /// resolution, frame rate, or codec changes the remaining record time.
    private var estimatedTimeLeft: String {
        let values = try? FileManager.default.attributesOfFileSystem(forPath: NSHomeDirectory())
        guard let free = values?[.systemFreeSize] as? NSNumber else { return "—" }
        let baseMegabits: Double
        switch camera.videoResolution {
        case .p720: baseMegabits = 5
        case .p1080: baseMegabits = 12
        case .p4K: baseMegabits = 35
        }
        let rateFactor = max(0.5, Double(camera.frameRate) / 30)
        let codecFactor = camera.videoCodec == .hevc ? 0.65 : 1.0
        let seconds = Double(truncating: free) * 8 / (baseMegabits * rateFactor * codecFactor * 1_000_000)
        let hours = Int(seconds) / 3_600
        if hours >= 24 { return "\(hours / 24)d \((hours % 24))h" }
        if hours >= 1 { return "\(hours)h \((Int(seconds) % 3_600) / 60)m" }
        return "\(max(1, Int(seconds) / 60))m"
    }

    private var usedStorageFraction: CGFloat {
        let values = try? FileManager.default.attributesOfFileSystem(forPath: NSHomeDirectory())
        guard let total = values?[.systemSize] as? NSNumber,
              let free = values?[.systemFreeSize] as? NSNumber,
              total.doubleValue > 0 else { return 0 }
        return min(1, max(0, 1 - free.doubleValue / total.doubleValue))
    }

    var body: some View {
        Group {
            if isCollapsed {
                // The recall ball is rendered by CameraScreen over the live
                // preview. Keep only this layout placeholder in the rail so
                // a hidden card cannot leave a second visible surface behind.
                Color.clear.frame(width: 132, height: 64)
            } else {
                ZStack(alignment: .topLeading) {
                    RoundedRectangle(cornerRadius: isExpanded ? 16 : 14, style: .continuous)
                        .fill(InCamTheme.graphite.opacity(isExpanded ? 0.90 : 0.60))
                        .glass(in: RoundedRectangle(cornerRadius: isExpanded ? 16 : 14, style: .continuous),
                               emphasized: isExpanded)

                    Group {
                        if isExpanded {
                            expandedContent
                        } else {
                            compactContent
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(isExpanded ? 12 : 9)
                }
                .frame(width: isExpanded ? 264 : 132,
                       height: isExpanded ? 140 : 64,
                       alignment: .topLeading)
                .clipShape(RoundedRectangle(cornerRadius: isExpanded ? 16 : 14, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: isExpanded ? 16 : 14, style: .continuous))
                .onTapGesture { isExpanded ? closeCard() : openCard() }
                .animation(.interpolatingSpring(stiffness: 300, damping: 25), value: isExpanded)
            }
        }
        .frame(width: isCollapsed ? 132 : (isExpanded ? 264 : 132),
               height: isCollapsed ? 64 : (isExpanded ? 140 : 64),
               alignment: .leading)
        // While visible, the compact widget physically follows the thumb.
        // Release springs it back to this one fixed home unless the leftward
        // hide threshold was crossed.
        .offset(x: !isCollapsed && !isExpanded ? dragOffset.width : 0,
                y: !isCollapsed && !isExpanded ? dragOffset.height : 0)
        .scaleEffect(x: isFoldingIntoCircle ? 0.30 : 1,
                     y: isFoldingIntoCircle ? 0.62 : 1,
                     anchor: .leading)
        .overlay(alignment: .leading) {
            if isFoldingIntoCircle {
                Circle()
                    .fill(.black)
                    .frame(width: 40, height: 40)
                    .transition(.scale(scale: 0.05))
            }
        }
        .offset(x: !isCollapsed && !isExpanded ? holdNudge : 0)
        .contentShape(Rectangle())
        .simultaneousGesture(DragGesture(minimumDistance: 3)
            .onChanged { gesture in
                guard !isCollapsed, !isExpanded else { return }
                var transaction = Transaction()
                transaction.animation = nil
                withTransaction(transaction) { dragOffset = gesture.translation }
            }
            .onEnded { gesture in
                guard !isCollapsed, !isExpanded else { return }
                if gesture.translation.width < -hideThreshold,
                   abs(gesture.translation.width) > abs(gesture.translation.height) {
                    foldIntoCircle()
                } else {
                    withAnimation(.interpolatingSpring(stiffness: 300, damping: 24)) {
                        dragOffset = .zero
                    }
                }
            })
        .onLongPressGesture(minimumDuration: 0.35, maximumDistance: .greatestFiniteMagnitude,
                            pressing: updateHoldCue, perform: {})
        .accessibilityLabel("Capture format and storage")
        .accessibilityValue("\(camera.videoResolution.rawValue), \(camera.frameRate) frames per second, \(camera.videoCodec.compactLabel)")
        .accessibilityHint("Tap to show supported capture choices")
        .accessibilityIdentifier("capture.monitoringCard")
    }

    private func foldIntoCircle() {
        guard !isFoldingIntoCircle else { return }
        withAnimation(.interpolatingSpring(stiffness: 330, damping: 25)) {
            isFoldingIntoCircle = true
            dragOffset = CGSize(width: -84, height: 0)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
            isCollapsed = true
            isFoldingIntoCircle = false
            dragOffset = .zero
        }
    }

    private func updateHoldCue(_ pressing: Bool) {
        holdToken = UUID()
        let token = holdToken
        guard pressing else {
            withAnimation(.interpolatingSpring(stiffness: 320, damping: 24)) {
                holdNudge = 0
            }
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            guard holdToken == token, !isCollapsed, !isExpanded else { return }
            withAnimation(.easeInOut(duration: 0.16).repeatForever(autoreverses: true)) {
                holdNudge = 7
            }
        }
    }

    private var compactContent: some View {
        VStack(alignment: .leading, spacing: 3) {
            Label("STORAGE LEFT", systemImage: "internaldrive")
                .font(.system(size: 7, weight: .semibold, design: .rounded))
                .foregroundStyle(InCamTheme.ivory.opacity(0.66))
            Text(freeStorageText)
                .font(.system(size: 15, weight: .bold, design: .rounded))
                .monospacedDigit()
            Text("TIME LEFT  \(estimatedTimeLeft)")
                .font(.system(size: 7, weight: .medium, design: .rounded))
                .foregroundStyle(InCamTheme.ivory.opacity(0.62))
                .lineLimit(1)
        }
        .foregroundStyle(InCamTheme.ivory)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private var expandedContent: some View {
        VStack(alignment: .leading, spacing: 11) {
            expandedHeader
            Divider().overlay(InCamTheme.ivory.opacity(0.16))
            HStack(spacing: 7) {
                formatChoice(camera.videoResolution.compactLabel, action: cycleResolution)
                formatChoice("\(camera.frameRate) FPS", action: cycleFrameRate)
                formatChoice(camera.videoCodec.compactLabel, action: cycleCodec)
                formatChoice(camera.logModeEnabled ? "LOG" : "SDR", action: toggleColorSpace)
            }
        }
        .foregroundStyle(InCamTheme.ivory)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var expandedHeader: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(estimatedTimeLeft)
                    .font(.system(size: 24, weight: .bold, design: .rounded))
                Spacer()
                Label("iPhone", systemImage: "iphone")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(InCamTheme.ivory.opacity(0.7))
            }
            GeometryReader { proxy in
                Capsule().fill(InCamTheme.ivory.opacity(0.18))
                    .overlay(alignment: .leading) { Capsule().fill(.yellow).frame(width: proxy.size.width * usedStorageFraction) }
            }
            .frame(height: 5)
            Text("\(freeStorageText) free · \(camera.videoResolution.compactLabel) \(camera.frameRate) FPS · \(camera.videoCodec.compactLabel)")
                .font(.system(size: 9, weight: .medium, design: .rounded))
                .foregroundStyle(InCamTheme.ivory.opacity(0.62))
        }
    }

    private func formatChoice(_ value: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(value)
                .font(.system(size: 9, weight: .bold, design: .rounded))
                .foregroundStyle(.yellow)
                .lineLimit(1)
                .minimumScaleFactor(0.65)
                .frame(maxWidth: .infinity, minHeight: 30)
                .background(.black.opacity(0.20), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(camera.isRecording)
        .opacity(camera.isRecording ? 0.45 : 1)
    }

    private func openCard() {
        onOpen()
        withAnimation(.interpolatingSpring(stiffness: 280, damping: 22)) { isExpanded = true }
    }

    private func closeCard() {
        withAnimation(.interpolatingSpring(stiffness: 300, damping: 25)) { isExpanded = false }
    }

    private func reveal() {
        withAnimation(.spring(response: 0.22, dampingFraction: 0.84)) { isCollapsed = false }
    }

    private func cycleResolution() {
        let choices = camera.availableVideoResolutions
        guard let index = choices.firstIndex(of: camera.videoResolution), !choices.isEmpty else { return }
        camera.setVideoResolution(choices[(index + 1) % choices.count])
    }

    private func cycleFrameRate() {
        let choices = camera.capabilities.frameRates.filter { [24, 25, 30, 60].contains($0) }
        guard let index = choices.firstIndex(of: camera.frameRate), !choices.isEmpty else { return }
        camera.setFrameRate(choices[(index + 1) % choices.count])
    }

    private func cycleCodec() {
        let choices = camera.availableVideoCodecs
        guard let index = choices.firstIndex(of: camera.videoCodec), !choices.isEmpty else { return }
        camera.setVideoCodec(choices[(index + 1) % choices.count])
    }

    private func toggleColorSpace() {
        camera.setLogModeEnabled(!camera.logModeEnabled)
    }
}

/// The user chooses which one concise status is shown in the former format
/// tile. This preference survives relaunches without pretending that a time
/// estimate is accurate before a real active-format bitrate is available.
private struct CaptureStatusTile: View {
    @EnvironmentObject private var camera: CameraController
    @State private var freeStorageText = "—"
    let onOpenDetails: () -> Void

    /// This is an estimate based on remaining device storage and the selected
    /// format. The actual duration is ultimately determined by the hardware
    /// encoder and scene complexity, neither of which is known before record.
    private var estimatedTimeLeft: String {
        let values = try? FileManager.default.attributesOfFileSystem(forPath: NSHomeDirectory())
        guard let free = values?[.systemFreeSize] as? NSNumber else { return "TIME —" }
        let baseMegabits: Double
        switch camera.videoResolution {
        case .p720: baseMegabits = 5
        case .p1080: baseMegabits = 12
        case .p4K: baseMegabits = 35
        }
        let frameRateFactor = max(0.5, Double(camera.frameRate) / 30)
        let codecFactor: Double = camera.videoCodec == .hevc ? 0.65 : 1
        let seconds = Double(truncating: free) * 8 / (baseMegabits * frameRateFactor * codecFactor * 1_000_000)
        let hours = Int(seconds) / 3_600
        if hours >= 24 { return "\(hours / 24)d \((hours % 24))h" }
        if hours >= 1 { return "\(hours)h \((Int(seconds) % 3_600) / 60)m" }
        return "\(max(1, Int(seconds) / 60))m"
    }

    private func availableStorage() -> String {
        let values = try? FileManager.default.attributesOfFileSystem(forPath: NSHomeDirectory())
        guard let free = values?[.systemFreeSize] as? NSNumber else { return "—" }
        return ByteCountFormatter.string(fromByteCount: free.int64Value, countStyle: .file)
    }

    var body: some View {
        Button {
            onOpenDetails()
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Label("STORAGE LEFT", systemImage: "internaldrive")
                    .font(.system(size: 7, weight: .semibold, design: .rounded))
                    .foregroundStyle(InCamTheme.ivory.opacity(0.58))
                Text(freeStorageText)
                    .font(.system(size: 14, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .lineLimit(1)
                Text("TIME LEFT  \(estimatedTimeLeft)")
                    .font(.system(size: 7, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(InCamTheme.ivory.opacity(0.56))
                    .lineLimit(1)
            }
            .foregroundStyle(InCamTheme.ivory)
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
            .frame(width: 112, height: 52, alignment: .leading)
            .glass(in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(0.60)
        .task { freeStorageText = availableStorage() }
        .accessibilityLabel("Storage left")
        .accessibilityValue("\(freeStorageText), estimated recording time \(estimatedTimeLeft)")
        .accessibilityHint("Tap to open resolution, frame rate, and codec choices")
    }
}

/// Small rectangular output controls that live directly below the Audio
/// meters, matching Ratio and Grid rather than introducing a second shape.
/// Each control cycles only through values reported by the current camera; an
/// unavailable hardware feature stays visibly unavailable instead of acting
/// like a setting that cannot actually be captured.
private struct CaptureFormatToolStack: View {
    @EnvironmentObject private var camera: CameraController
    @Binding var isExpanded: Bool
    let onOpen: () -> Void

    var body: some View {
        ZStack(alignment: .leading) {
            Button {
                let opening = !isExpanded
                isExpanded.toggle()
                if opening { onOpen() }
            } label: {
                Text("\(camera.videoResolution.compactLabel) \(camera.frameRate) FPS")
                    .font(.system(size: 8, weight: .bold, design: .rounded))
                    .lineLimit(1)
                    .foregroundStyle(InCamTheme.ivory)
                    .frame(width: 64, height: 34)
                    .glass(in: RoundedRectangle(cornerRadius: 10, style: .continuous), emphasized: isExpanded)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Video format")
            .accessibilityValue("\(camera.videoResolution.compactLabel), \(camera.frameRate) frames per second")
            .accessibilityHint("Tap to show resolution, frame rate, codec, RAW, and Log choices")

            if isExpanded {
                HStack(spacing: 8) {
                    formatButton(title: "RES", value: camera.videoResolution.compactLabel, action: cycleResolution)
                    formatButton(title: "FPS", value: "\(camera.frameRate)", action: cycleFrameRate)
                    formatButton(title: "CODEC", value: camera.videoCodec.compactLabel, action: cycleCodec)
                    formatButton(title: "RAW", value: camera.rawPhotoSupported ? "PHOTO" : "N/A", action: rawStatus)
                        .opacity(camera.rawPhotoSupported ? 1 : 0.45)
                    formatButton(title: "LOG", value: camera.logModeEnabled ? "ON" : "OFF", action: toggleLog)
                }
                .offset(x: 72)
                .transition(.move(edge: .leading).combined(with: .opacity))
            }
        }
        // The option buttons are siblings of the main button, never nested
        // inside it. A tap on 4K, 30 FPS, or a codec therefore changes only
        // that value and cannot re-trigger the main panel button.
        .frame(width: 64, height: 34, alignment: .leading)
        .disabled(camera.isRecording)
        .opacity(camera.isRecording ? 0.48 : 1)
    }

    private func formatButton(title: String, value: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 1) {
                Text(value).font(.system(size: 9, weight: .bold, design: .rounded)).lineLimit(1)
                Text(title).font(.system(size: 6, weight: .semibold, design: .rounded))
            }
            .foregroundStyle(InCamTheme.ivory)
            .frame(width: 64, height: 34)
            // The adjacent choices are deliberately quieter than the fixed
            // format button. Log alone carries a selected-state emphasis.
            .background(.black.opacity(0.24), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .glass(in: RoundedRectangle(cornerRadius: 10, style: .continuous), emphasized: title == "LOG" && camera.logModeEnabled)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(value)
    }

    private func cycleResolution() {
        let choices = camera.availableVideoResolutions
        guard let index = choices.firstIndex(of: camera.videoResolution), !choices.isEmpty else { return }
        camera.setVideoResolution(choices[(index + 1) % choices.count])
    }

    private func cycleFrameRate() {
        let choices = camera.capabilities.frameRates.filter { [24, 25, 30, 60].contains($0) }
        guard let index = choices.firstIndex(of: camera.frameRate), !choices.isEmpty else { return }
        camera.setFrameRate(choices[(index + 1) % choices.count])
    }

    private func cycleCodec() {
        let choices = camera.availableVideoCodecs
        guard let index = choices.firstIndex(of: camera.videoCodec), !choices.isEmpty else { return }
        camera.setVideoCodec(choices[(index + 1) % choices.count])
    }

    private func rawStatus() {
        camera.lastError = camera.rawPhotoSupported
            ? "RAW is supported by this camera. RAW saving will be enabled with the dedicated photo pipeline."
            : "RAW is unavailable on this camera's current format."
    }

    private func toggleLog() {
        camera.setLogModeEnabled(!camera.logModeEnabled)
    }
}

/// A small in-camera audio card. The complete audio page still exists in
/// Settings; this surface is intentionally limited to the controls that can
/// be changed quickly while framing a shot.
private struct CompactAudioInspector: View {
    @EnvironmentObject private var camera: CameraController
    let onClose: () -> Void
    var usesOwnBackground = true

    var body: some View {
        content
            .foregroundStyle(InCamTheme.ivory)
            .accessibilityIdentifier("audio.compactInspector")
    }

    @ViewBuilder private var content: some View {
        VStack(alignment: .leading, spacing: 6) {
            channelModeSelector
            routeMenu(title: "INPUT", value: selectedInputName, isMuted: false) {
                if !camera.isRecording, !camera.audioInputs.isEmpty {
                    ForEach(camera.audioInputs) { input in
                        Button(input.name) { camera.selectAudioInput(input.id) }
                    }
                } else {
                    Text("Unavailable")
                }
            }
            routeMenu(title: "OUTPUT", value: outputName, isMuted: camera.audioOutputMode == .system) {
                ForEach(AudioOutputMode.allCases) { mode in
                    Button(mode == .system ? "None" : "Speaker") {
                        camera.setAudioOutputMode(mode)
                    }
                }
            }
            // Specific live L/R values and a real dBFS reference make the
            // expanded widget useful without recreating the old tall meter.
            Text(liveMeterReadout)
                .font(.system(size: 8, weight: .semibold, design: .monospaced))
                .foregroundStyle(InCamTheme.ivory.opacity(0.72))
                .frame(maxWidth: .infinity, alignment: .trailing)
            Text("−60  −48  −36  −24  −18  −12  −6  0 dBFS")
                .font(.system(size: 7, weight: .medium, design: .monospaced))
                .foregroundStyle(InCamTheme.ivory.opacity(0.48))
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(10)
        .frame(width: 244, alignment: .leading)
        .modifier(AudioInspectorBackground(isVisible: usesOwnBackground))
    }

    private var selectedInputName: String {
        camera.audioInputs.first(where: { $0.id == camera.audioInputID })?.name ?? "None"
    }

    private var outputName: String {
        camera.audioOutputMode == .system ? "None" : "Speaker"
    }

    private var liveMeterReadout: String {
        let left = camera.audioLevels.indices.contains(0) ? String(format: "%.0f", camera.audioLevels[0]) : "—"
        let right = camera.audioLevels.indices.contains(1) ? String(format: "%.0f", camera.audioLevels[1]) : "—"
        return "L \(left)   R \(right) dBFS"
    }

    private var channelModeSelector: some View {
        HStack(spacing: 4) {
            ForEach(AudioChannelMode.allCases) { mode in
                Button(mode == .mono ? "MONO" : "STEREO") { camera.setAudioChannelMode(mode) }
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(camera.audioChannelMode == mode ? .yellow : InCamTheme.ivory.opacity(0.55))
                    .frame(maxWidth: .infinity, minHeight: 24)
                    .glass(in: RoundedRectangle(cornerRadius: 7, style: .continuous), emphasized: camera.audioChannelMode == mode)
                    .accessibilityLabel(mode.rawValue)
            }
        }
        .disabled(camera.isRecording)
    }

    private func routeMenu<MenuItems: View>(title: String, value: String, isMuted: Bool,
                                             @ViewBuilder items: () -> MenuItems) -> some View {
        Menu(content: items) {
            HStack(spacing: 4) {
                Text(title).font(.system(size: 7, weight: .bold))
                Spacer(minLength: 3)
                Text(value).lineLimit(1)
                    .foregroundStyle(isMuted ? InCamTheme.ivory.opacity(0.42) : InCamTheme.ivory)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 7, weight: .bold))
            }
            .font(.system(size: 8, weight: .medium))
            .frame(height: 24)
            .padding(.horizontal, 7)
            .glass(in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
    }
}

/// Familiar digital-audio meter markings. These are dBFS (not dBu or LUFS):
/// 0 dBFS is the digital ceiling, −6 is close to clipping, and −18 dBFS is a
/// common production reference. The live bars are the real input channels.
private struct AudioDecibelScale: View {
    let height: CGFloat
    private let marks = ["0", "−6", "−12", "−18", "−24", "−36", "−48", "−60"]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(marks, id: \.self) { mark in
                HStack(spacing: 3) {
                    Rectangle()
                        .fill(mark == "0" ? .red : InCamTheme.ivory.opacity(0.28))
                        .frame(width: mark == "0" ? 9 : 6, height: 1)
                    Text(mark)
                        .font(.system(size: 7, weight: mark == "0" ? .bold : .medium, design: .monospaced))
                        .foregroundStyle(mark == "0" ? .red : InCamTheme.ivory.opacity(0.64))
                }
                .frame(maxHeight: .infinity, alignment: .top)
            }
        }
        .frame(height: height)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Audio scale in decibels full scale")
        .accessibilityValue("0, minus 6, minus 12, minus 18, minus 24, minus 36, minus 48, minus 60")
    }
}

/// Resting audio controls are intentionally small. A tap expands their
/// routing and channel controls upward, preserving the lower-left anchor.
private struct AudioMeterLauncher: View {
    @EnvironmentObject private var camera: CameraController
    let levels: [Float]
    let isExpanded: Bool
    @Binding var isCollapsed: Bool
    /// Shares the edge pull exactly, so recall is a real unfolding card and
    /// never a delayed reappearance after the gesture has ended.
    let revealProgress: CGFloat
    let onTap: () -> Void
    // Match the compact Storage and Scope cards, so the lower-left rail reads
    // as one intentional set of monitoring surfaces.
    private let restingWidth: CGFloat = 132
    private let inspectorWidth: CGFloat = 264
    @State private var dragOffset: CGSize = .zero
    @State private var isFoldingIntoCircle = false
    @State private var holdNudge: CGFloat = 0
    @State private var holdToken = UUID()

    var body: some View {
        Group {
            if isCollapsed {
                ZStack(alignment: .leading) {
                    compactAudioSurface
                        .offset(x: -restingWidth * (1 - revealProgress))
                    MonitoringEdgeHandle()
                        .offset(x: -30)
                        .opacity(revealProgress > 0.02 ? 0 : 1)
                }
                .frame(width: restingWidth, height: 40, alignment: .leading)
                .clipped()
            } else {
                audioCard
            }
        }
        .offset(x: !isCollapsed && !isExpanded ? dragOffset.width : 0,
                y: !isCollapsed && !isExpanded ? dragOffset.height : 0)
        .scaleEffect(x: isFoldingIntoCircle ? 0.30 : 1,
                     y: isFoldingIntoCircle ? 1 : 1,
                     anchor: .leading)
        .overlay(alignment: .leading) {
            if isFoldingIntoCircle {
                Circle().fill(.black).frame(width: 40, height: 40)
                    .transition(.scale(scale: 0.05))
            }
        }
        .offset(x: !isCollapsed && !isExpanded ? holdNudge : 0)
        .contentShape(Rectangle())
        .simultaneousGesture(DragGesture(minimumDistance: 3)
            .onChanged { gesture in
                guard !isCollapsed, !isExpanded else { return }
                var transaction = Transaction()
                transaction.animation = nil
                withTransaction(transaction) { dragOffset = gesture.translation }
            }
            .onEnded { gesture in
                guard abs(gesture.translation.width) > abs(gesture.translation.height) else {
                    snapBack()
                    return
                }
                if isCollapsed, gesture.translation.width > 6 {
                    reveal()
                } else if !isCollapsed, gesture.translation.width < -14 {
                    foldIntoCircle()
                } else {
                    snapBack()
                }
            })
        .onLongPressGesture(minimumDuration: 0.35, maximumDistance: .greatestFiniteMagnitude,
                            pressing: updateHoldCue, perform: {})
        .accessibilityLabel("Audio input and meters")
        .accessibilityHint("Tap to open input, output, and channel settings. Swipe left to hide")
        .accessibilityIdentifier("camera.audio")
        .accessibilityAction(named: "Open audio controls", onTap)
    }

    private var audioCard: some View {
        ZStack(alignment: .bottomLeading) {
            // One persistent surface—not two cards inserted and removed by
            // SwiftUI. Its bottom stays on the meter baseline while its
            // geometry springs between compact and inspector sizes.
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: isExpanded ? 16 : 14, style: .continuous)
                    .fill(InCamTheme.graphite.opacity(isExpanded ? 0.90 : 0.86))
                    .glass(in: RoundedRectangle(cornerRadius: isExpanded ? 16 : 14, style: .continuous), emphasized: true)

                if isExpanded {
                    // This content is revealed by the same growing card and
                    // clipped to it—there is no opacity fade or second panel.
                    VStack(alignment: .leading, spacing: 7) {
                        HStack(spacing: 6) {
                            Label("AUDIO", systemImage: "waveform")
                                .font(.system(size: 10, weight: .bold, design: .rounded))
                                .foregroundStyle(InCamTheme.ivory)
                            Spacer()
                            Text(camera.audioChannelMode == .mono ? "MONO" : "STEREO")
                                .font(.system(size: 8, weight: .bold, design: .rounded))
                                .foregroundStyle(.yellow)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(.black.opacity(0.20), in: Capsule())
                        }
                        Divider().overlay(InCamTheme.ivory.opacity(0.14))
                        CompactAudioInspector(onClose: onTap, usesOwnBackground: false)
                        Divider().overlay(InCamTheme.ivory.opacity(0.14))
                        AudioLevelMeters(levels: levels, height: 18, showsChannelLabels: true,
                                         orientation: .horizontal, showsTrackBackground: true,
                                         trackOpacity: 0.38, usesNeutralMeterColor: true)
                            .frame(width: inspectorWidth - 20, height: 24)
                    }
                    .padding(10)
                } else {
                    compactAudioMeters
                }
            }
            .frame(width: isExpanded ? inspectorWidth : restingWidth,
                   height: isExpanded ? 212 : 40,
                   alignment: .topLeading)
            .clipShape(RoundedRectangle(cornerRadius: isExpanded ? 16 : 14, style: .continuous))
            .animation(.interpolatingSpring(stiffness: 300, damping: 25), value: isExpanded)
            // Bottom alignment here, rather than an additional y-offset,
            // makes the inspector grow up from the compact meter.
        }
        // The expanded inspector owns its real layout height. That lets the
        // left rail reflow the Scope above it instead of painting Audio over
        // another widget.
        .frame(width: isExpanded ? inspectorWidth : restingWidth,
               height: isExpanded ? 212 : 40,
               alignment: .bottomLeading)
        .zIndex(isExpanded ? 20 : 0)
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .onTapGesture { expandAudio() }
        .animation(.interpolatingSpring(stiffness: 300, damping: 25), value: isExpanded)
    }

    private var compactAudioSurface: some View {
        RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(InCamTheme.graphite.opacity(0.86))
            .glass(in: RoundedRectangle(cornerRadius: 14, style: .continuous), emphasized: true)
            .overlay { compactAudioMeters }
            .frame(width: restingWidth, height: 40)
    }

    private var compactAudioMeters: some View {
        AudioLevelMeters(levels: levels, height: 20, showsChannelLabels: true,
                         orientation: .horizontal, showsTrackBackground: true,
                         trackOpacity: 0.38, usesNeutralMeterColor: true)
            .frame(width: restingWidth - 16)
            .frame(width: restingWidth, height: 40)
    }

    private func expandAudio() {
        // `onTap` toggles the parent binding. Limit every compact-card
        // gesture to opening so a double tap/hold cannot immediately close it.
        guard !isExpanded else { return }
        let feedback = UIImpactFeedbackGenerator(style: .medium)
        feedback.prepare()
        feedback.impactOccurred()
        onTap()
    }

    private func reveal() {
        withAnimation(.spring(response: 0.22, dampingFraction: 0.84)) { isCollapsed = false }
    }

    private func snapBack() {
        withAnimation(.interpolatingSpring(stiffness: 300, damping: 24)) {
            dragOffset = .zero
        }
    }

    private func foldIntoCircle() {
        guard !isFoldingIntoCircle else { return }
        withAnimation(.interpolatingSpring(stiffness: 330, damping: 25)) {
            isFoldingIntoCircle = true
            dragOffset = CGSize(width: -84, height: 0)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
            isCollapsed = true
            isFoldingIntoCircle = false
            dragOffset = .zero
        }
    }

    private func updateHoldCue(_ pressing: Bool) {
        holdToken = UUID()
        let token = holdToken
        guard pressing else {
            withAnimation(.interpolatingSpring(stiffness: 320, damping: 24)) { holdNudge = 0 }
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            guard holdToken == token, !isCollapsed, !isExpanded else { return }
            withAnimation(.easeInOut(duration: 0.16).repeatForever(autoreverses: true)) {
                holdNudge = 7
            }
        }
    }
}

/// Lets the expanded audio controls join their launcher's one continuous glass
/// rectangle instead of drawing a second card with a visible break.
private struct AudioInspectorBackground: ViewModifier {
    let isVisible: Bool

    @ViewBuilder func body(content: Content) -> some View {
        if isVisible {
            content.glass(in: RoundedRectangle(cornerRadius: 12, style: .continuous), emphasized: true)
        } else {
            content
        }
    }
}

/// An intentionally invisible layout anchor for a hidden monitor. Retrieval
/// is handled by the large black-bezel gesture surface and its bulge, so this
/// cannot become a difficult, outlined side tab again.
private struct MonitoringEdgeHandle: View {
    var body: some View {
        Color.clear
            .frame(width: 18, height: 52)
            .accessibilityHidden(true)
    }
}

/// Scope display and selection live below the capture-format control. This is
/// a real, visible monitor rectangle rather than a tiny status icon. Its graph
/// is drawn from `sceneScopeSamples`, which the controller clears when Off;
/// it never runs as a hidden per-frame workload.
private struct SceneScopeTool: View {
    let mode: SceneScopeMode
    let redSamples: [Float]
    let greenSamples: [Float]
    let blueSamples: [Float]
    @Binding var isExpanded: Bool
    @Binding var isCollapsed: Bool
    /// The compact scope follows the same direct right-pull as the bezel.
    let revealProgress: CGFloat
    @Binding var isFocused: Bool
    /// Opens the detail monitor from its visible compact rectangle.
    let onTap: (Bool) -> Void
    /// Restores a folded monitor to its compact rectangle first, so opening a
    /// hidden monitor does not accidentally jump straight to its detail view.
    let onRestore: () -> Void
    /// An expanded monitor pages directly between Histogram and Waveform.
    let onSwipe: () -> Void
    /// The global location is passed to the picker so its selected row can be
    /// presented directly beneath the thumb that opened it.
    let onLongPress: (CGPoint) -> Void
    @State private var dragOffset: CGSize = .zero
    @State private var isFoldingIntoCircle = false
    @State private var holdNudge: CGFloat = 0
    @State private var holdToken = UUID()

    // The compact monitor intentionally shares Storage's footprint. Its
    // detailed state grows over the HUD rather than changing the rail layout.
    private var scopeWidth: CGFloat { isExpanded ? 264 : 132 }
    private var scopeHeight: CGFloat { isExpanded ? 160 : 60 }

    var body: some View {
        Group {
            if isCollapsed {
                // A folded scope is recalled exclusively through its visible
                // chart ball. Leaving a clear layout placeholder here avoids
                // a hidden scope surface competing for that ball's touch.
                Color.clear.frame(width: 132, height: 60)
            } else {
                Button(action: openScope) {
                    scopeSurface
                }
                .buttonStyle(.plain)
            }
        }
        // A normal tap opens the detailed monitor. Its expanded state pages
        // between Histogram and Waveform with a short horizontal swipe.
        .frame(width: scopeWidth, height: scopeHeight)
        .offset(x: !isCollapsed && !isExpanded ? dragOffset.width : 0,
                y: !isCollapsed && !isExpanded ? dragOffset.height : 0)
        .scaleEffect(x: isFoldingIntoCircle ? 0.30 : 1,
                     y: isFoldingIntoCircle ? 0.67 : 1,
                     anchor: .leading)
        .overlay(alignment: .leading) {
            if isFoldingIntoCircle {
                Circle().fill(.black).frame(width: 40, height: 40)
                    .transition(.scale(scale: 0.05))
            }
        }
        .offset(x: !isCollapsed && !isExpanded ? holdNudge : 0)
        .contentShape(Rectangle())
        // A quiet monitor stays visible without competing with active
        // controls; tapping it restores full opacity immediately.
        .opacity(isFocused ? 1 : 0.42)
        .animation(.easeOut(duration: 0.12), value: isFocused)
        .animation(.interpolatingSpring(stiffness: 280, damping: 22), value: isExpanded)
        .simultaneousGesture(DragGesture(minimumDistance: 4)
            .onChanged { value in
                guard !isCollapsed, !isExpanded else { return }
                var transaction = Transaction()
                transaction.animation = nil
                withTransaction(transaction) { dragOffset = value.translation }
            }
            .onEnded { value in
                guard abs(value.translation.width) > abs(value.translation.height) else {
                    snapBack()
                    return
                }
                if isCollapsed, value.translation.width > 8 {
                    onRestore()
                    return
                }
                if isExpanded, abs(value.translation.width) > 14 {
                    onSwipe()
                    return
                }
                // A deliberate right-to-left swipe folds the monitor into its
                // edge tab. Tapping or dragging the tab right restores it.
                guard !isCollapsed,
                      (value.startLocation.x >= scopeWidth * 0.6 || value.startLocation.y <= 28),
                      value.translation.width < -24 else {
                    snapBack()
                    return
                }
                foldIntoCircle()
            })
        .onChange(of: isCollapsed) { _, collapsed in
            guard !collapsed else { return }
            withAnimation(.interpolatingSpring(stiffness: 300, damping: 24)) {
                dragOffset = .zero
            }
        }
        .onLongPressGesture(minimumDuration: 0.35, maximumDistance: .greatestFiniteMagnitude,
                            pressing: updateHoldCue, perform: {})
        .accessibilityLabel("Image scope")
        .accessibilityValue(mode.label)
        .accessibilityHint(isExpanded
            ? "Swipe left or right to change between Histogram and Waveform"
            : "Tap for the detailed monitor")
        .accessibilityIdentifier("sceneScope.choose")
    }

    private func openScope() {
        // The ball restores compact first. From here, one deliberate tap is
        // the only path into the detailed Histogram/Waveform card.
        guard !isCollapsed, !isExpanded else { return }
        onTap(false)
    }

    private func snapBack() {
        withAnimation(.interpolatingSpring(stiffness: 300, damping: 24)) {
            dragOffset = .zero
        }
    }

    private func foldIntoCircle() {
        guard !isFoldingIntoCircle else { return }
        withAnimation(.interpolatingSpring(stiffness: 330, damping: 25)) {
            isFoldingIntoCircle = true
            dragOffset = CGSize(width: -84, height: 0)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
            isExpanded = false
            isCollapsed = true
            isFocused = false
            isFoldingIntoCircle = false
            dragOffset = .zero
        }
    }

    private func updateHoldCue(_ pressing: Bool) {
        holdToken = UUID()
        let token = holdToken
        guard pressing else {
            withAnimation(.interpolatingSpring(stiffness: 320, damping: 24)) { holdNudge = 0 }
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            guard holdToken == token, !isCollapsed, !isExpanded else { return }
            withAnimation(.easeInOut(duration: 0.16).repeatForever(autoreverses: true)) {
                holdNudge = 7
            }
        }
    }

    private var scopeSurface: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 17, style: .continuous)
                .fill(InCamTheme.graphite.opacity(0.86))
            scopeGraphic
            VStack(spacing: 0) {
                HStack(spacing: 4) {
                    Text(mode.label)
                        .font(.system(size: isExpanded ? 12 : 9, weight: .medium, design: .rounded))
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.down")
                        .font(.system(size: isExpanded ? 11 : 8, weight: .semibold))
                }
                .padding(.horizontal, isExpanded ? 16 : 10)
                .padding(.top, isExpanded ? 13 : 8)
                Spacer(minLength: 0)
                if isExpanded {
                    scopePager
                        .padding(.bottom, 10)
                } else if mode == .off {
                    Text("HOLD TO SELECT")
                        .font(.system(size: 7, weight: .bold, design: .rounded))
                        .foregroundStyle(InCamTheme.ivory.opacity(0.46))
                        .padding(.bottom, 8)
                }
            }
            .foregroundStyle(mode == .off ? InCamTheme.ivory.opacity(0.54) : .yellow)
        }
        .glass(in: RoundedRectangle(cornerRadius: 17, style: .continuous), emphasized: mode != .off)
    }

    private var scopePager: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(mode == .histogram ? InCamTheme.ivory : InCamTheme.ivory.opacity(0.30))
                .frame(width: 5, height: 5)
            Circle()
                .fill(mode == .waveform ? InCamTheme.ivory : InCamTheme.ivory.opacity(0.30))
                .frame(width: 5, height: 5)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Scope page")
        .accessibilityValue(mode == .waveform ? "Waveform, page 2 of 2" : "Histogram, page 1 of 2")
    }

    @ViewBuilder private var scopeGraphic: some View {
        Canvas { context, size in
            let gridColor = Color.white.opacity(0.13)
            let inset: CGFloat = isExpanded ? 18 : 11
            let top: CGFloat = isExpanded ? 38 : 25
            let bottom: CGFloat = isExpanded ? 24 : 12
            let graph = CGRect(x: inset, y: top, width: size.width - inset * 2, height: size.height - top - bottom)
            for fraction in stride(from: CGFloat(0), through: 1, by: 0.2) {
                var horizontal = Path()
                horizontal.move(to: CGPoint(x: graph.minX, y: graph.minY + graph.height * fraction))
                horizontal.addLine(to: CGPoint(x: graph.maxX, y: graph.minY + graph.height * fraction))
                context.stroke(horizontal, with: .color(gridColor), lineWidth: 0.5)
            }
            for fraction in stride(from: CGFloat(0), through: 1, by: 0.1) {
                var vertical = Path()
                vertical.move(to: CGPoint(x: graph.minX + graph.width * fraction, y: graph.minY))
                vertical.addLine(to: CGPoint(x: graph.minX + graph.width * fraction, y: graph.maxY))
                context.stroke(vertical, with: .color(gridColor), style: StrokeStyle(lineWidth: 0.5, dash: [2, 3]))
            }
            guard mode != .off, !redSamples.isEmpty else { return }
            if mode == .histogram {
                let bandHeight = graph.height / 3
                let channels: [([Float], Color)] = [
                    (redSamples, .red), (greenSamples, .green), (blueSamples, .blue)
                ]
                for (index, channel) in channels.enumerated() {
                    let band = CGRect(x: graph.minX,
                                      y: graph.minY + CGFloat(index) * bandHeight,
                                      width: graph.width,
                                      height: max(1, bandHeight - 2))
                    drawHistogram(channel.0, color: channel.1, in: band, context: &context)
                }
            } else {
                // A waveform is displayed as an RGB parade: each real channel
                // owns a third of the rectangle, matching video-monitor UI.
                drawWaveform(redSamples, color: .red, in: graph, band: 0, context: &context)
                drawWaveform(greenSamples, color: .green, in: graph, band: 1, context: &context)
                drawWaveform(blueSamples, color: .blue, in: graph, band: 2, context: &context)
            }
        }
        .padding(2)
    }

    private func drawHistogram(_ samples: [Float], color: Color, in graph: CGRect, context: inout GraphicsContext) {
        let width = graph.width / CGFloat(max(1, samples.count))
        var path = Path()
        for (index, sample) in samples.enumerated() {
            let x = graph.minX + CGFloat(index) * width
            let y = graph.maxY - graph.height * CGFloat(sample)
            index == 0 ? path.move(to: CGPoint(x: x, y: y)) : path.addLine(to: CGPoint(x: x, y: y))
        }
        path.addLine(to: CGPoint(x: graph.maxX, y: graph.maxY))
        path.addLine(to: CGPoint(x: graph.minX, y: graph.maxY))
        path.closeSubpath()
        context.fill(path, with: .color(color.opacity(isExpanded ? 0.22 : 0.16)))
        context.stroke(path, with: .color(color.opacity(0.9)), lineWidth: isExpanded ? 1.25 : 0.8)
    }

    private func drawWaveform(_ samples: [Float], color: Color, in graph: CGRect, band: Int, context: inout GraphicsContext) {
        let bandWidth = graph.width / 3
        var path = Path()
        for (index, sample) in samples.enumerated() {
            let x = graph.minX + CGFloat(band) * bandWidth + bandWidth * CGFloat(index) / CGFloat(max(1, samples.count - 1))
            let y = graph.maxY - graph.height * CGFloat(sample)
            index == 0 ? path.move(to: CGPoint(x: x, y: y)) : path.addLine(to: CGPoint(x: x, y: y))
        }
        context.stroke(path, with: .color(color.opacity(0.78)), lineWidth: isExpanded ? 1.05 : 0.75)
    }
}

/// Vertical picker shown at the hold location. The active scope deliberately
/// occupies the middle row, which is the same point as the user's thumb.
private struct SceneScopeChoiceColumn: View {
    let selection: SceneScopeMode
    let onSelect: (SceneScopeMode) -> Void

    private var centeredModes: [SceneScopeMode] {
        let modes = SceneScopeMode.allCases
        guard let index = modes.firstIndex(of: selection) else { return modes }
        return [modes[(index + modes.count - 1) % modes.count],
                selection,
                modes[(index + 1) % modes.count]]
    }

    var body: some View {
        VStack(spacing: 4) {
            ForEach(centeredModes) { mode in
                Button { onSelect(mode) } label: {
                    Text(mode.compactLabel)
                        .font(.system(size: 8, weight: .bold, design: .rounded))
                        .foregroundStyle(mode == selection ? .yellow : InCamTheme.ivory.opacity(0.66))
                        .frame(width: 72, height: 30)
                        .glass(in: RoundedRectangle(cornerRadius: 10, style: .continuous), emphasized: mode == selection)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(mode.label)
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .simultaneousGesture(DragGesture(minimumDistance: 12)
            .onEnded { value in
                guard abs(value.translation.height) > abs(value.translation.width) else { return }
                let modes = SceneScopeMode.allCases
                guard let current = modes.firstIndex(of: selection) else { return }
                // Swiping down advances through the monitor modes; swiping up
                // reverses it. The re-render recenters the new selection.
                let direction = value.translation.height > 0 ? 1 : -1
                onSelect(modes[(current + direction + modes.count) % modes.count])
            })
        .accessibilityIdentifier("sceneScope.options")
    }
}

/// The mousepad color control cycles lightweight preview looks on tap.
/// Holding it opens the full Camera Colors workspace.
private struct ColorWorkspaceLauncher: View {
    let diameter: CGFloat
    let activeLookName: String?
    let onTap: () -> Void
    let onOpenWorkspace: () -> Void
    @State private var suppressTap = false
    @State private var isHolding = false

    var body: some View {
        Button {
            if suppressTap {
                suppressTap = false
            } else {
                onTap()
            }
        } label: {
            ZStack {
                Circle()
                    .fill(AngularGradient(colors: [.red, .purple, .blue, .cyan, .green, .yellow, .red], center: .center))
                Circle()
                    .fill(.black)
                    .padding(diameter * 0.17)
                Circle()
                    .stroke(isHolding ? .yellow : InCamTheme.ivory.opacity(0.64),
                            lineWidth: isHolding ? 2 : 1)
            }
            .frame(width: diameter, height: diameter)
            .shadow(color: .black.opacity(0.34), radius: 3, y: 1)
            .scaleEffect(isHolding ? 1.14 : 1)
            .overlay {
                if isHolding {
                    Circle()
                        .stroke(.yellow.opacity(0.40), lineWidth: 2)
                        .scaleEffect(1.28)
                        .transition(.scale.combined(with: .opacity))
                }
            }
            // A secondary pointer click is a useful simulator/Desktop stand-in
            // for the touch-and-hold action. The UIKit recognizer passes
            // primary clicks through to the enclosing Button, so a normal
            // click still cycles looks.
            .overlay {
                SecondaryClickCapture(action: openWorkspaceFromSecondaryClick)
                    .clipShape(Circle())
            }
        }
        .buttonStyle(.plain)
        .animation(.interpolatingSpring(stiffness: 320, damping: 22), value: isHolding)
        .simultaneousGesture(
            LongPressGesture(minimumDuration: 0.45, maximumDistance: 90)
                .onChanged { _ in
                    withAnimation(.interpolatingSpring(stiffness: 320, damping: 22)) {
                        isHolding = true
                    }
                }
                .onEnded { _ in
                    withAnimation(.interpolatingSpring(stiffness: 320, damping: 22)) {
                        isHolding = false
                    }
                    suppressTap = true
                    onOpenWorkspace()
                }
        )
        .accessibilityLabel("Color profiles")
        .accessibilityValue(activeLookName ?? "Neutral")
        .accessibilityHint("Tap to cycle preview looks. Touch and hold to open the Camera Colors editor.")
        .accessibilityIdentifier("cameraColors.workspaceLauncher")
    }

    private func openWorkspaceFromSecondaryClick() {
        suppressTap = true
        withAnimation(.interpolatingSpring(stiffness: 320, damping: 22)) {
            isHolding = true
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            withAnimation(.interpolatingSpring(stiffness: 320, damping: 22)) {
                isHolding = false
            }
            onOpenWorkspace()
        }
    }
}

/// Lets a mouse secondary click reach a SwiftUI control without swallowing
/// primary finger/mouse events that the regular Button already owns.
private struct SecondaryClickCapture: UIViewRepresentable {
    let action: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(action: action)
    }

    func makeUIView(context: Context) -> SecondaryClickPassthroughView {
        let view = SecondaryClickPassthroughView()
        view.backgroundColor = .clear
        let recognizer = UITapGestureRecognizer(target: context.coordinator,
                                                 action: #selector(Coordinator.didSecondaryClick))
        recognizer.buttonMaskRequired = .secondary
        view.addGestureRecognizer(recognizer)
        return view
    }

    func updateUIView(_ view: SecondaryClickPassthroughView, context: Context) {
        context.coordinator.action = action
    }

    final class Coordinator: NSObject {
        var action: () -> Void

        init(action: @escaping () -> Void) {
            self.action = action
        }

        @objc func didSecondaryClick() {
            action()
        }
    }
}

private final class SecondaryClickPassthroughView: UIView {
    /// Receive only a secondary pointer button. Returning nil for all normal
    /// touches lets the SwiftUI Button behind this view handle ordinary taps.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard event?.buttonMask.contains(.secondary) == true else { return nil }
        return super.hitTest(point, with: event)
    }
}

private struct ColorProfileTray: View {
    let onOpenWorkspace: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text("PROFILES")
                .font(.system(size: 8, weight: .bold, design: .rounded))
                .foregroundStyle(.yellow)
            Button("EDIT") { onOpenWorkspace() }
                .font(.system(size: 9, weight: .bold, design: .rounded))
                .foregroundStyle(InCamTheme.ivory)
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .frame(width: 20, height: 24)
            }
            .foregroundStyle(InCamTheme.ivory.opacity(0.72))
        }
        .padding(.horizontal, 10)
        .frame(height: 42)
        .glass(in: Capsule(), emphasized: true)
        .accessibilityIdentifier("cameraColors.profileTray")
    }
}

private struct CaptureButton: View {
    @EnvironmentObject private var camera: CameraController
    var size: CGFloat = 70

    var body: some View {
        Button { camera.capture() } label: {
            ZStack {
                if camera.mode == .photo && camera.isCapturingPhoto {
                    // A square is an immediate, camera-style acknowledgement
                    // that a still image is currently being captured.
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(.white)
                        .frame(width: size * 0.48, height: size * 0.48)
                } else {
                    Circle()
                        .fill(camera.mode == .video ? InCamTheme.record : .white)
                        .frame(width: size, height: size)
                }
                if camera.isRecording {
                    RoundedRectangle(cornerRadius: 5)
                        .fill(.white)
                        .frame(width: 25, height: 25)
                }
            }
            .frame(width: size + 12, height: size + 12)
            .glass(in: Circle(), emphasized: camera.isRecording)
        }
        .buttonStyle(PressScaleStyle())
        .accessibilityLabel(camera.mode == .photo ? "Take photo" : (camera.isRecording ? "Stop recording" : "Record"))
        .accessibilityIdentifier("camera.capture")
    }
}
