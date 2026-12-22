import SwiftUI

/// Login (QR ile Doğrula) akış ekranı — QR tara → consent → işlem → başarı.
struct LoginFlowView: View {
    let onFinish: () -> Void
    let onToast: (String) -> Void
    /// Kart yok: akış kapanır, kart ekleme açılır; istek bu payload ile sürer.
    let onNeedsCard: (String) -> Void
    @StateObject private var vm: LoginViewModel

    /// `initialPayload` = deep-link URL (varsa QR tarama atlanır, doğrudan o nonce ile başlar).
    init(onFinish: @escaping () -> Void,
         onToast: @escaping (String) -> Void = { _ in },
         onNeedsCard: @escaping (String) -> Void = { _ in },
         initialPayload: String? = nil) {
        self.onFinish = onFinish
        self.onToast = onToast
        self.onNeedsCard = onNeedsCard
        _vm = StateObject(wrappedValue: LoginViewModel(initialPayload: initialPayload))
    }

    var body: some View {
        ZStack {
            Theme.background.ignoresSafeArea()
            switch vm.step {
            case .scanning:
                QRScanStepView(onResult: { vm.onQr($0) }, onCancel: onFinish)
            case .loadingPartner, .processing:
                ProcessingStepView()
            case .consent:
                consentOverlay
            case .faceCapture:
                // Canlı yüz adımı — yalnız bilet FaceRefJpegB64 taşıyorsa gelir (demo değilse).
                // Kare alınamazsa giriş GÖNDERİLMEZ: `faceCaptureCancelled` nonce'u iptal edip
                // hata ekranına düşer (fail-closed).
                LoginFaceView(
                    // Ekrandaki % göstergesi için; referans cihazdan DIŞARI çıkmaz.
                    faceRefB64: vm.pendingFaceRef,
                    // Doğrulamanın tek hareketi bu nonce'tan türetilir (enclave de aynısını türetir).
                    loginNonce: vm.nonce,
                    onSuccess: { png, crop, metrics, proof in
                        vm.faceCaptured(selfiePNG: png, cropJPEG: crop, metrics: metrics, moveProof: proof)
                    },
                    onCancel: { moveFailed in vm.faceCaptureCancelled(moveFailed: moveFailed) })
            case .faceRetry(let message):
                FaceRetryStepView(message: message,
                                  onRetry: { vm.retryFace() },
                                  onCancel: { vm.reject() })
            case .needsCard:
                Color.clear.onAppear {
                    onToast(L.t("add_card_for_request"))
                    if let payload = vm.rawPayload { onNeedsCard(payload) } else { onFinish() }
                }
            case .success:
                // Ayrı "Başarılı" ekranı yok (Android paritesi): partnere geri dön (deeplink) + toast + kapat.
                Color.clear.onAppear {
                    vm.openReturnIfValid(status: "success")
                    onToast(L.t("identity_verified"))
                    onFinish()
                }
            case .rejected:
                Color.clear.onAppear {
                    vm.openReturnIfValid(status: "cancelled")
                    onFinish()
                }
            case .failed(let title, let message, let offersReset):
                FailedStepView(
                    title: title,
                    message: message,
                    onReset: resetAction(enabled: offersReset),
                    onClose: {
                        vm.openReturnIfValid(status: "cancelled")
                        onFinish()
                    })
            }
        }
        .animation(.easeInOut(duration: 0.2), value: vm.step)
        // Akış terminal duruma ulaşmadan kapatılırsa nonce'u iptal et (partner bekletmede kalmasın).
        .onDisappear { vm.onFlowDismissed() }
    }

    /// Okunamayan kart verisini temizleyen "Sil" eylemi — yalnız [enabled] iken sunulur.
    ///
    /// Temizlik sonrası cüzdanı elle tazelemek gerekmiyor: akış kapanınca RootView'in
    /// `fullScreenCover(onDismiss:)`'i zaten `appState.refresh()` çağırıyor.
    private func resetAction(enabled: Bool) -> (() -> Void)? {
        guard enabled else { return nil }
        return {
            vm.resetCardData()
            onToast(L.t("card_data_cleared"))
            vm.openReturnIfValid(status: "cancelled")
            onFinish()
        }
    }

    private var consentOverlay: some View {
        ZStack(alignment: .bottom) {
            Color.black.opacity(0.5).ignoresSafeArea()
            if let info = vm.partnerInfo {
                ConsentBottomSheet(info: info, onApprove: { vm.approve() }, onReject: { vm.reject() })
                    .transition(.move(edge: .bottom))
            }
        }
    }

}

/// Yüz eşleşmedi: aynı QR ile yeniden dene ya da vazgeç.
private struct FaceRetryStepView: View {
    let message: String
    let onRetry: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            Spacer()
            Text(L.t("login_face_mismatch_title"))
                .font(.system(size: 22, weight: .bold))
                .foregroundColor(Theme.onSurface)
            Text(message)
                .font(.system(size: 15))
                .foregroundColor(Theme.onSurfaceVariant)
                .multilineTextAlignment(.center)
            Spacer()
            PrimaryGradientButton(title: L.t("btn_retry"), action: onRetry)
            Button(action: onCancel) {
                Text(L.t("btn_cancel"))
                    .font(.system(size: 15))
                    .foregroundColor(Theme.onSurfaceVariant)
            }
            .buttonStyle(.plain)
        }
        .padding(24)
    }
}

/// QR tarama adımı — Android QR ViewFlipper. Kamera (arka) + QRScanner.
private struct QRScanStepView: View {
    let onResult: (String) -> Void
    let onCancel: () -> Void
    @Environment(\.openURL) private var openURL

    // QR kamerası 1080p (format sistemin — bkz. CameraController.configure), varsayılan 2x açılır.
    // `zoom` butonun seçili durumu için.
    @StateObject private var camera = CameraController(position: .back, defaultZoom: 2.0)
    @State private var scanner = QRScanner()
    @State private var zoom: CGFloat = 2.0
    @State private var scanLineDown = false
    @State private var scanned = false
    /// Son dokunarak odaklama — periyodik merkez taraması bundan sonra bir süre bekler.
    @State private var lastTapFocus: Date?

    /// Okunana kadar merkeze yeniden odak taraması aralığı (bkz. CameraController.focus).
    private static let focusScanInterval: UInt64 = 2_500_000_000

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            // Dokunulan yere odaklanır — merkez taraması yetmezse kullanıcının elinde bir yol olsun.
            CameraPreview(camera: camera, onTapDevicePoint: { point in
                lastTapFocus = Date()
                camera.focus(at: point)
            })
            .ignoresSafeArea()

            if camera.permissionDenied || camera.configurationFailed {
                VStack(spacing: 12) {
                    Image(systemName: "video.slash.fill").font(.system(size: 40)).foregroundStyle(.white)
                    Text(L.t("camera_permission_required")).foregroundStyle(.white)
                    if camera.permissionDenied {
                        Button(L.t("btn_open_settings")) {
                            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                VStack {
                    closeButton
                    Spacer()
                }
            } else {
                VStack {
                    closeButton

                    Text(L.t("scan_qr_instruction"))
                        .font(.system(size: 16, weight: .bold)).foregroundColor(.white)
                        .padding(10).background(.black.opacity(0.5), in: Capsule())

                    Spacer()

                    // Mavi köşe çerçevesi + tarama çizgisi animasyonu (Android paritesi)
                    ZStack {
                        ScanCornersShape()
                            .stroke(Color(hex: "#2979FF"),
                                    style: StrokeStyle(lineWidth: 4, lineCap: .square))
                            .frame(width: 240, height: 240)

                        Rectangle()
                            .fill(LinearGradient(
                                colors: [.clear, Color(hex: "#2979FF"), .clear],
                                startPoint: .leading, endPoint: .trailing))
                            .frame(width: 232, height: 3)
                            .offset(y: scanLineDown ? 116 : -116)
                    }
                    .frame(width: 240, height: 240)

                    Spacer()

                    // Marka görseli — alt orta, ekran genişliğinin 1/5'i (Android paritesi)
                    Image("scanBrand")
                        .resizable()
                        .scaledToFit()
                        .frame(width: UIScreen.main.bounds.width / 5)
                        .padding(.bottom, 64)
                }

                // Zoom butonu — sağ alt köşe (2x, varsayılan seçili). Tekrar basınca 1x.
                zoomPill("2x", active: abs(zoom - 2.0) < 0.01) {
                    let target: CGFloat = abs(zoom - 2.0) < 0.01 ? 1.0 : 2.0
                    zoom = target
                    camera.setZoom(target)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                .padding(.trailing, 16)
                .padding(.bottom, 40)
            }
        }
        .onAppear {
            scanner.onResult = { payload in
                scanned = true
                camera.stop()
                Log.info("QR okundu (login)", category: .flow)
                onResult(payload)
            }
            camera.onFrame = { buf, o in scanner.process(buf, orientation: o) }
            camera.start()
            withAnimation(.easeInOut(duration: 1.8).repeatForever(autoreverses: true)) {
                scanLineDown = true
            }
        }
        .onDisappear { camera.stop() }
        // Açılışta ve okunana kadar aralıkla merkeze tam odak taraması (bkz. CameraController.focus).
        // Görünüm kaybolunca görev iptal olur.
        .task {
            try? await Task.sleep(nanoseconds: 600_000_000)
            while !Task.isCancelled && !scanned {
                if lastTapFocus.map({ Date().timeIntervalSince($0) > 4 }) ?? true {
                    camera.focus()
                }
                try? await Task.sleep(nanoseconds: Self.focusScanInterval)
            }
        }
    }

    private var closeButton: some View {
        HStack {
            Button(action: onCancel) {
                Image(systemName: "xmark").font(.system(size: 18, weight: .semibold))
                    .foregroundColor(.white).padding(12)
                    .background(.black.opacity(0.4), in: Circle())
            }
            Spacer()
        }
        .padding(16)
    }

    /// Sağ alt köşe zoom pill butonu (2x).
    private func zoomPill(_ label: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(.white)
                .frame(width: 52, height: 40)
                .background(
                    active ? Theme.themePrimary : Color.black.opacity(0.5),
                    in: RoundedRectangle(cornerRadius: 20)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 20)
                        .stroke(.white.opacity(active ? 0.9 : 0.3), lineWidth: active ? 1.5 : 1)
                )
        }
    }
}

/// QR tarama çerçevesi köşe braketleri — Android `view/ScanFrameView` eşdeğeri.
/// Tam dikdörtgen yerine 4 köşeyi (her biri L şeklinde) çizer.
private struct ScanCornersShape: Shape {
    var cornerLength: CGFloat = 28

    func path(in rect: CGRect) -> Path {
        var p = Path()
        let cl = cornerLength

        // Üst-sol
        p.move(to: CGPoint(x: rect.minX, y: rect.minY + cl))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.minX + cl, y: rect.minY))

        // Üst-sağ
        p.move(to: CGPoint(x: rect.maxX - cl, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + cl))

        // Alt-sağ
        p.move(to: CGPoint(x: rect.maxX, y: rect.maxY - cl))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.maxX - cl, y: rect.maxY))

        // Alt-sol
        p.move(to: CGPoint(x: rect.minX + cl, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - cl))

        return p
    }
}
