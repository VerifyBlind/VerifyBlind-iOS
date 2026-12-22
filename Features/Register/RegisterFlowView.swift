import SwiftUI
import UIKit

/// Kayıt akışı ekranı — Android stepper + ViewFlipper (Hazırlık/MRZ/NFC/Liveness/İşlem/Başarı).
struct RegisterFlowView: View {
    let isDemo: Bool
    let onFinish: () -> Void
    /// Kart eklendi: ayrı başarı ekranı yok, cüzdana ya da bekleyen site isteğine geçilir.
    let onCardAdded: () -> Void

    @StateObject private var vm: RegisterViewModel

    // Yarıda kalan akışın ardından "bir sorun mu yaşadınız?" — yalnız HATA sonrası ve sıklık
    // sınırlı (bkz. FlowFeedbackPrompt).
    @State private var showFeedbackPrompt = false
    @State private var showFeedbackForm = false
    @State private var feedbackStep: FlowFeedbackPrompt.FlowStep?
    /// Kutu hata sonrası mı, yarıda bırakma sonrası mı açıldı — metin buna göre değişir.
    @State private var promptIsAbandonment = false

    init(isDemo: Bool, legalVersion: String = LegalTerms.baselineVersion,
         onFinish: @escaping () -> Void, onCardAdded: @escaping () -> Void) {
        self.isDemo = isDemo
        self.onCardAdded = {
            Task { await FlowTelemetry.shared.endFlow() }
            onCardAdded()
        }
        // Kapanış TEK yerden sarmalanır: `onFinish` gövdede dört ayrı yerden çağrılıyor (başarı,
        // "hayır" cevabı, form kapanışı, yarıda çıkış) ve akış etiketini her birinde ayrı ayrı
        // temizlemek er ya da geç bir dalda unutulurdu.
        self.onFinish = {
            Task { await FlowTelemetry.shared.endFlow() }
            onFinish()
        }
        let model = RegisterViewModel(isDemo: isDemo)
        model.legalVersion = legalVersion
        _vm = StateObject(wrappedValue: model)
    }

    var body: some View {
        ZStack {
            Theme.background.ignoresSafeArea()
            switch vm.step {
            case .liveness:
                // Liveness tam ekran (Android ayrı LivenessActivity). Demo: sahnelenen hareketler + chip yok.
                LivenessView(
                    viewModel: LivenessViewModel(
                        events: vm.isDemo ? LivenessViewModel.demoEvents : vm.events,
                        chipPhotoData: vm.isDemo ? nil : vm.chipPhoto,
                        isDemo: vm.isDemo,
                        flowNonce: vm.flowNonce,
                        // Canlı benzerlik akışı girdileri — üçü de varsa canlılık sürerken
                        // enclave'e kare gönderilir. Yoksa ekran bugünkü gibi (yalnız cihaz
                        // kapısı) çalışır ve kullanıcı hiçbir şey kaybetmez.
                        flowId: vm.flowId,
                        enclavePubKey: vm.enclavePubKeyForStreaming,
                        dg2Raw: vm.dg2RawForStreaming),
                    onSuccess: { selfie, crop, score, diag in
                        vm.onLiveness(selfie: selfie, antiSpoofCrop: crop, score: score, diagnostics: diag)
                    },
                    onCancel: leaveLiveness,
                    onFailure: { vm.onLivenessFailed($0, photo: $1, diagnostics: $2) },
                    onCandidates: { vm.onLivenessCandidates($0) }
                )
            case .processing:
                ProcessingStepView(showFlowSteps: true)
            case .success:
                Color.clear.onAppear { onCardAdded() }
            case .failed(let title, let message, let offersSettings):
                FailedStepView(title: title, message: message,
                               offersSettings: offersSettings, onClose: closeAfterFailure)
            case .biometricConsent:
                ZStack(alignment: .bottom) {
                    VStack(spacing: 0) {
                        header
                        StepperHeader(steps: [L.t("step_prepare"), L.t("step_mrz"), L.t("step_nfc")], current: 3)
                        Spacer()
                    }
                    Color.black.opacity(0.5).ignoresSafeArea()
                    BiometricConsentSheet(
                        isDemo: vm.isDemo,
                        onApprove: { vm.approveBiometricConsent() },
                        onReject: leaveFlow
                    )
                    .transition(.move(edge: .bottom))
                }
            default:
                VStack(spacing: 0) {
                    header
                    StepperHeader(steps: [L.t("step_prepare"), L.t("step_mrz"), L.t("step_nfc")],
                                  current: currentStepIndex)
                    stepContent
                }
            }
        }
        .alert(L.t(promptIsAbandonment ? "feedback_prompt_title_left" : "feedback_prompt_title"),
               isPresented: $showFeedbackPrompt) {
            Button(L.t("feedback_prompt_yes")) { showFeedbackForm = true }
            Button(L.t("feedback_prompt_no"), role: .cancel) { onFinish() }
        } message: {
            // Yarıda bırakan kişiye "bir sorun mu yaşadınız?" demek başarısızlık varsayar; oysa
            // telefonu çalmış da olabilir. Metin suçlayıcı değil, davetkâr olmalı.
            Text(L.t(promptIsAbandonment ? "feedback_prompt_message_left" : "feedback_prompt_message"))
        }
        .alert(L.t("mrz_rescan_needed"), isPresented: $vm.showMrzRescanAlert) {
            Button(L.t("common_ok"), role: .cancel) {}
        }
        .sheet(isPresented: $showFeedbackForm, onDismiss: onFinish) {
            FeedbackView(prefilledSubject: feedbackStep.map { FlowFeedbackPrompt.subject(for: $0) },
                         diagnosticPhoto: vm.diagnosticSelfie,
                         chipPhoto: vm.chipAlignedPhoto,
                         diagnostics: vm.livenessDiagnostics,
                         flowId: vm.flowId)
        }
    }

    /// Hata ekranı kapatılırken: uygunsa geri bildirim teklif et, değilse doğrudan çık.
    private func closeAfterFailure() {
        offerFeedback(step: vm.failedAtStep, isAbandonment: false)
    }

    /// Akıştan YARIDA çıkış (geri tuşu ya da biyometrik rızayı reddetme).
    ///
    /// Neden hatalı akış kadar önemli: bir hatayı sunucu zaten açıklıyor — kod, profil, skor
    /// elimizde. Yarıda bırakanlar hakkındaysa huninin "hangi adımda kaybettik" demesi dışında
    /// HİÇBİR şey bilmiyoruz; tek kaynak kullanıcının kendisi. Hazırlık ekranından geri dönene
    /// sorulmaz: henüz hiçbir şey denemedi.
    private func leaveFlow() {
        offerFeedback(step: abandonedStep, isAbandonment: true)
    }

    /// Canlılık ekranından çıkış — akıştan tamamen çıkarır (bkz. `onLivenessCancel`).
    ///
    /// Canlılık düştükten sonra "Vazgeç" diyen kişi sıradan bir vazgeçen değil: bir hatayla
    /// karşılaştı. Kutunun metni buna göre seçilir (Android `hadErrorInFlow` paritesi).
    private func leaveLiveness() {
        vm.onLivenessCancel()
        offerFeedback(step: abandonedStep, isAbandonment: !vm.livenessDidFail)
    }

    private func offerFeedback(step: FlowFeedbackPrompt.FlowStep?, isAbandonment: Bool) {
        // Demo akışı gerçek bir deneme değil — geri bildirim istatistiğini de kirletmemeli.
        guard !vm.isDemo, let step, FlowFeedbackPrompt.shouldOffer() else {
            onFinish()
            return
        }
        FlowFeedbackPrompt.markShown()   // "hayır" dese de sayaç işler — amaç sıklığı sınırlamak
        feedbackStep = step
        promptIsAbandonment = isAbandonment
        showFeedbackPrompt = true
    }

    /// Kullanıcının bıraktığı adım = ulaştığı EN İLERİ adım (anlık adım değil: liveness iptal
    /// edilince akış MRZ'ye düşüyor ve anlık adım vazgeçme noktasını yanlış gösterirdi).
    /// Hazırlığa kadar gelip geri dönen için nil → sorulmaz.
    private var abandonedStep: FlowFeedbackPrompt.FlowStep? { vm.furthestFlowStep }

    private var currentStepIndex: Int {
        switch vm.step {
        case .preparation: return 1
        case .mrz: return 2
        case .nfc: return 3
        default: return 4
        }
    }

    @ViewBuilder private var stepContent: some View {
        switch vm.step {
        case .preparation:
            PreparationStepView(vm: vm)
        case .mrz:
            MRZScanStepView(isDemo: vm.isDemo, onResult: { vm.onMrz($0) })
        case .nfc:
            NfcStepView(
                status: vm.nfcStatus,
                isDemo: vm.isDemo,
                documentType: vm.documentType,
                retryMessage: vm.nfcRetryMessage,
                onStart: {
                    if vm.isDemo {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { vm.demoAfterNfc() }
                    } else {
                        vm.startNfc()
                    }
                },
                onRetry: { vm.retryNfc() }
            )
        default:
            EmptyView()
        }
    }

    /// Geri oku: önce BIR ADIM geri (NFC → MRZ, MRZ → Hazırlık); geri gidilecek adım
    /// kalmadıysa akıştan çık. Eskiden her adımda doğrudan çıkıyordu, yani NFC'de kartı
    /// okutamayan kullanıcı el sıkışma dahil her şeyi baştan yapıyordu.
    private func goBack() {
        if vm.stepBack() { return }
        leaveFlow()
    }

    private var header: some View {
        HStack(spacing: 8) {
            Button(action: goBack) {
                Image(systemName: "arrow.left").font(.system(size: 18)).foregroundColor(Theme.onSurface)
                    .frame(width: 40, height: 40)
            }
            Text(L.t("stepper_title_add_card"))
                .font(.system(size: 17, weight: .medium))
                .foregroundColor(Theme.onSurface)
            Spacer()
            Color.clear.frame(width: 40, height: 40)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 8)
        .background(Theme.surface)
    }
}

// MARK: - Hazırlık

private struct PreparationStepView: View {
    @ObservedObject var vm: RegisterViewModel

    @State private var privacyDoc: PrivacyDoc? = nil
    @State private var loadingPrivacy = false

    private let tips: [(String, String, String)] = [
        ("sun.max", "tip1_title", "tip1_desc"),
        ("lightbulb", "tip2_title", "tip2_desc"),
        ("iphone", "tip3_title", "tip3_desc"),
        ("eyeglasses", "tip4_title", "tip4_desc"),
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                Text(L.t("prepare_title"))
                    .font(.system(size: 18, weight: .bold))
                    .foregroundColor(Theme.onSurface)

                // Onay kutuları ve düğme kaydırmadan görünsün diye yalnız başlıklar.
                ForEach(tips, id: \.0) { tip in
                    HStack(alignment: .center, spacing: 10) {
                        IconCircle(systemName: tip.0, fill: Theme.blueSoft, tint: Theme.themePrimary, size: 24)
                        Text(L.t(tip.1)).font(.system(size: 13, weight: .semibold)).foregroundColor(Theme.onSurface)
                        Spacer()
                    }
                }

                Spacer().frame(height: 2)

                if !vm.isDemo {
                    Button {
                        if let url = URL(string: "https://verifyblind.com/terms") { UIApplication.shared.open(url) }
                    } label: {
                        consentLink(L.t("read_terms"))
                    }
                    .buttonStyle(.plain)
                    consentBox("legal_terms_checkbox", isOn: $vm.termsAccepted)

                    // Aydınlatma Metni link (Android tvPrivacyNoticeCardAdd paritesi)
                    Button {
                        fetchPrivacy()
                    } label: {
                        if loadingPrivacy {
                            ProgressView().frame(height: 20)
                        } else {
                            consentLink(L.t("read_privacy_notice"))
                        }
                    }
                    .buttonStyle(.plain)
                    consentBox("kvkk_consent_checkbox", isOn: $vm.kvkkAccepted)

                    Button {
                        privacyDoc = PrivacyDoc(text: L.t("biometric_consent_body"))
                    } label: {
                        consentLink(L.t("read_biometric_consent"))
                    }
                    .buttonStyle(.plain)
                    consentBox("biometric_consent_checkbox", isOn: $vm.biometricAccepted)
                }

                PrimaryGradientButton(title: L.t("btn_start"),
                                      enabled: vm.consentsComplete && !vm.isStarting,
                                      loading: vm.isStarting) { vm.begin() }
                    .padding(.top, 4)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
        }
        .sheet(item: $privacyDoc) { doc in PrivacyNoticeView(text: doc.text) }
        // Demo: KVKK onayını otomatik işaretle + 3sn sonra "Başla" (normal akış etkilenmez).
        // Hazırlık adımında değilsek (kullanıcı önceden ilerlediyse) geç tetik yok sayılır.
        .onAppear {
            guard vm.isDemo else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                if vm.isDemo && vm.step == .preparation { vm.begin() }
            }
        }
    }

    private func consentLink(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 13))
            .foregroundColor(Theme.themePrimary)
            .underline()
    }

    private func consentBox(_ key: String, isOn: Binding<Bool>) -> some View {
        Button { isOn.wrappedValue.toggle() } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: isOn.wrappedValue ? "checkmark.square.fill" : "square")
                    .font(.system(size: 20))
                    .foregroundColor(isOn.wrappedValue ? Theme.themePrimary : Theme.onSurfaceVariant)
                Text(L.t(key))
                    .font(.system(size: 12))
                    .foregroundColor(Theme.onSurface)
                    .multilineTextAlignment(.leading)
                Spacer()
            }
        }
        .buttonStyle(.plain)
    }

    private func fetchPrivacy() {
        guard !loadingPrivacy else { return }
        loadingPrivacy = true
        Task { @MainActor in
            defer { loadingPrivacy = false }
            var text = L.t("privacy_notice_load_failed")
            do {
                let resp = try await VerifyAPI.shared.privacyNotice()
                let t = resp.text ?? ""
                text = t.isEmpty ? L.t("privacy_notice_load_error") : t
            } catch {
                Log.warning("Aydınlatma metni yüklenemedi", error: error, category: .flow)
            }
            privacyDoc = PrivacyDoc(text: text)
        }
    }
}

// MARK: - MRZ tarama

private struct MRZScanStepView: View {
    var isDemo: Bool = false
    let onResult: (MRZParser.Result) -> Void
    @Environment(\.openURL) private var openURL
    @StateObject private var camera = CameraController(position: .back)
    @State private var scanner = MRZScanner()
    @State private var scanLineProgress: CGFloat = 0

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea(edges: .bottom)
            CameraPreview(camera: camera).ignoresSafeArea(edges: .bottom)

            if camera.permissionDenied || camera.configurationFailed {
                cameraError
            } else {
                GeometryReader { geo in
                    let frameW = geo.size.width * 0.85
                    let frameH = frameW / 1.58  // credit card aspect ratio (Android 1.58:1)
                    let frameX = (geo.size.width - frameW) / 2
                    let usable = geo.size.height - 120  // reserve bottom for text
                    // Çerçeve, üstündeki kart ipucuna yer açmak için ortadan biraz
                    // aşağıda durur (0.5 → 0.60); alttaki talimat metniyle çakışmaz.
                    let frameY = usable * 0.60 - frameH / 2

                    ZStack(alignment: .topLeading) {
                        // Dark overlay outside scan frame
                        Color.black.opacity(0.55)
                            .mask(
                                Rectangle().fill(.white)
                                    .reverseMask(
                                        RoundedRectangle(cornerRadius: 8)
                                            .frame(width: frameW, height: frameH)
                                            .position(x: frameX + frameW / 2, y: frameY + frameH / 2)
                                    )
                            )

                        // Corner brackets
                        MRZCornerBrackets(frameX: frameX, frameY: frameY, w: frameW, h: frameH)

                        // Animated scan line
                        RoundedRectangle(cornerRadius: 2)
                            .fill(
                                LinearGradient(
                                    colors: [.clear, Color(red: 0.13, green: 0.39, blue: 0.94).opacity(0.8), .clear],
                                    startPoint: .leading, endPoint: .trailing
                                )
                            )
                            .frame(width: frameW - 8, height: 3)
                            .position(x: frameX + frameW / 2,
                                      y: frameY + 4 + (frameH - 8) * scanLineProgress)
                            .animation(.linear(duration: 1.6).repeatForever(autoreverses: true), value: scanLineProgress)

                        // Kart görseli: kullanıcının gözü kameranın ortasında olduğu için
                        // hangi yüzün istendiğini metin değil, bu görsel anlatır.
                        //
                        // Genişlik, çerçevenin ÜSTÜNDE kalan boşluğa göre kısılır: sabit
                        // oranda çizilince kart küçük cihazlarda ekran dışına taşıyordu.
                        // GeometryReader yalnız alt güvenli alanı yok sayar; üstte geo
                        // zaten güvenli alanın altından başlar, bu yüzden çentik payı
                        // eklemeye gerek yok — sadece küçük bir nefes payı bırakılır.
                        let hintTopInset: CGFloat = 8
                        let hintGap: CGFloat = 12   // kart ile tarama çerçevesi arası
                        let hintMaxW = MRZCardHint.widthThatFits(
                            available: frameY - hintTopInset - hintGap,
                            preferred: frameW * 1.0375
                        )
                        if hintMaxW > 0 {
                            MRZCardHint(cardW: hintMaxW)
                                .frame(width: geo.size.width)
                                .position(x: geo.size.width / 2,
                                          y: frameY - MRZCardHint.totalHeight(cardW: hintMaxW) / 2 - hintGap)
                        }
                    }
                    .ignoresSafeArea(edges: .bottom)

                    // Bottom instructions
                    VStack(spacing: 4) {
                        // "ARKA" amber+bold: kırmızı kamera ekranında hata sinyali okunur.
                        (Text(L.t("scan_mrz_instruction_prefix"))
                            .font(.system(size: 16, weight: .semibold)).foregroundColor(.white)
                         + Text(L.t("scan_mrz_instruction_emphasis"))
                            .font(.system(size: 19, weight: .heavy))
                            .foregroundColor(Color(red: 1, green: 0.702, blue: 0.192))  // #FFB331
                         + Text(L.t("scan_mrz_instruction_suffix"))
                            .font(.system(size: 16, weight: .semibold)).foregroundColor(.white))
                            .accessibilityLabel(L.t("scan_mrz_instruction"))
                        Text(L.t("scan_mrz_subtitle"))
                            .font(.system(size: 13)).foregroundColor(Color(white: 0.69))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 32)
                    }
                    .frame(width: geo.size.width)
                    .position(x: geo.size.width / 2, y: geo.size.height - 70)
                }
                .onAppear {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                        scanLineProgress = 1
                    }
                }
            }
        }
        .onAppear {
            if isDemo {
                camera.start()
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                    camera.stop()
                    onResult(MRZParser.Result(documentNumber: "A12345678", dateOfBirth: "920101",
                                              dateOfExpiry: "301231", documentType: "ID"))
                }
            } else {
                scanner.onResult = { r in
                    camera.stop()
                    Log.info("MRZ okundu (register): type=\(r.documentType)", category: .nfc)
                    onResult(r)
                }
                camera.onFrame = { buf, o in scanner.process(buf, orientation: o) }
                camera.start()
            }
        }
        .onDisappear { camera.stop() }
    }

    private var cameraError: some View {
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
    }
}

/// Kimlik kartının ARKA yüzünü, MRZ bölgesi kesikli kırmızı çerçeveyle işaretlenmiş
/// halde gösterir. Android `layoutCardVisual` + `viewMrzZone` eşdeğeri.
private struct MRZCardHint: View {
    let cardW: CGFloat

    /// Android layout_constraintDimensionRatio="1.586:1".
    private static let cardRatio: CGFloat = 1.586

    static func totalHeight(cardW: CGFloat) -> CGFloat {
        cardW / cardRatio
    }

    /// `available` dikey boşluğa sığan en geniş kart genişliği (en fazla `preferred`).
    /// Boşluk minimum kart için bile yetmiyorsa 0 döner → ipucu çizilmez.
    static func widthThatFits(available: CGFloat, preferred: CGFloat) -> CGFloat {
        guard available > 0 else { return 0 }
        let fitted = min(preferred, available * cardRatio)
        return fitted >= minCardW ? fitted : 0
    }

    /// Bu genişliğin altında kart okunaksız hale gelir; hiç göstermemek daha iyi.
    private static let minCardW: CGFloat = 120

    var body: some View {
        let cardH = cardW / Self.cardRatio

        ZStack(alignment: .bottom) {
            Image("kimlikCard")
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: cardW, height: cardH)
                .clipShape(RoundedRectangle(cornerRadius: 6))

            // MRZ bölgesi: kartın alt %38'i (Android layout_constraintHeight_percent).
            RoundedRectangle(cornerRadius: 10)
                .fill(Color(red: 1, green: 0, blue: 0).opacity(0.094))  // #18FF0000
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(
                            Color(red: 0.933, green: 0.133, blue: 0.133),  // #EE2222
                            style: StrokeStyle(lineWidth: 2.5, dash: [10, 5])
                        )
                )
                .frame(width: cardW - 6, height: cardH * 0.38)
                .padding(.bottom, 3)
        }
        .shadow(color: .black.opacity(0.5), radius: 8, y: 2)
        .accessibilityElement()
        .accessibilityLabel(L.t("scan_mrz_card_hint_a11y"))
    }
}

/// Dört köşede L-şekilli braket çizer (Android ScanFrameView eşdeğeri).
private struct MRZCornerBrackets: View {
    let frameX: CGFloat
    let frameY: CGFloat
    let w: CGFloat
    let h: CGFloat

    private let len: CGFloat = 24
    private let thick: CGFloat = 3
    private let color = Color.white.opacity(0.95)

    var body: some View {
        Canvas { ctx, _ in
            let corners: [(CGFloat, CGFloat, CGFloat, CGFloat)] = [
                (frameX, frameY, 1, 1),
                (frameX + w, frameY, -1, 1),
                (frameX, frameY + h, 1, -1),
                (frameX + w, frameY + h, -1, -1)
            ]
            for (cx, cy, dx, dy) in corners {
                var hp = Path(); hp.move(to: CGPoint(x: cx, y: cy)); hp.addLine(to: CGPoint(x: cx + dx * len, y: cy))
                var vp = Path(); vp.move(to: CGPoint(x: cx, y: cy)); vp.addLine(to: CGPoint(x: cx, y: cy + dy * len))
                ctx.stroke(hp, with: .color(color), lineWidth: thick)
                ctx.stroke(vp, with: .color(color), lineWidth: thick)
            }
        }
    }
}

extension View {
    func reverseMask<M: View>(_ mask: M) -> some View {
        self.mask(
            ZStack {
                Rectangle().fill(.white)
                mask.blendMode(.destinationOut)
            }
            .compositingGroup()
        )
    }
}

// MARK: - NFC

private struct NfcStepView: View {
    let status: String
    var isDemo: Bool = false
    var documentType: String = "ID"
    var retryMessage: String? = nil
    var onStart: () -> Void = {}
    var onRetry: () -> Void = {}

    var body: some View {
        VStack(spacing: 24) {
            Spacer()
            if let retry = retryMessage {
                // Recoverable (kart kaydı/bağlantı koptu) — akış kırılmaz, tekrar dene.
                ZStack {
                    Circle().stroke(Theme.error.opacity(0.25), lineWidth: 2).frame(width: 160, height: 160)
                    Image(systemName: "wave.3.right").font(.system(size: 56)).foregroundColor(Theme.error)
                }
                Text(retry)
                    .font(.system(size: 16)).foregroundColor(Theme.onSurface)
                    .multilineTextAlignment(.center).padding(.horizontal, 40)
                PrimaryGradientButton(title: L.t("handshake_retry"), action: onRetry)
                    .padding(.horizontal, 40)
            } else {
                ZStack {
                    Circle().stroke(Theme.nfcRing.opacity(0.3), lineWidth: 2).frame(width: 200, height: 200)
                    Circle().stroke(Theme.nfcRing.opacity(0.2), lineWidth: 2).frame(width: 150, height: 150)
                    Image(systemName: "wave.3.right")
                        .font(.system(size: 64))
                        .foregroundColor(Theme.themePrimary)
                }
                Text(documentType == "PASSPORT" ? L.t("nfc_passport_instruction") : L.t("nfc_id_card_instruction"))
                    .font(.system(size: 16))
                    .foregroundColor(Theme.onSurface)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 40)
                Text(isDemo ? L.t("nfc_searching") : status)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(Theme.onSurfaceVariant)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Gerçek: NFC okumayı başlat. Demo: ~2s sonra biyometrik rızaya geç (onStart parent'ta sürer).
        .onAppear { onStart() }
    }
}

// MARK: - İşlem

struct ProcessingStepView: View {
    /// Kayıt akışında kart okuma ve yüz doğrulama BİTMİŞTİR; sunucu doğrulaması sürerken kullanıcı
    /// nerede olduğunu görmeli — bu adım saniyeler sürüyor ve tek spinner ne olduğunu anlatmıyordu
    /// (Android `layoutProcessingSteps` paritesi). QR doğrulamada bu iki adım yok → yalnız sunucu
    /// satırı gösterilir, tıpkı Android'in `qrMode` dalında olduğu gibi.
    var showFlowSteps: Bool = false

    var body: some View {
        VStack(spacing: 20) {
            Spacer()
            BrandPulseLogo()
            Text(L.t("processing_title")).font(.system(size: 20, weight: .bold)).foregroundColor(Theme.onSurface)
            Text(L.t("processing_subtitle")).font(.system(size: 14)).foregroundColor(Theme.onSurfaceVariant)

            VStack(alignment: .leading, spacing: 10) {
                if showFlowSteps {
                    ProcessingStepRow(titleKey: "step_card_read", done: true)
                }
                ProcessingStepRow(titleKey: "step_server_verifying", done: false)
            }
            .padding(.top, 8)

            Spacer()
            VStack(spacing: 6) {
                Text(L.t("secure_connection_title")).font(.system(size: 13, weight: .semibold)).foregroundColor(Theme.primary)
                Text(L.t("secure_connection_desc")).font(.system(size: 12)).foregroundColor(Theme.onSurfaceVariant)
                    .multilineTextAlignment(.center)
            }
            .padding(.horizontal, 40).padding(.bottom, 40)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.background.ignoresSafeArea())
    }
}

/// İşlem ekranındaki tek adım satırı: biten adım yeşil tik, süren adım dönen gösterge.
private struct ProcessingStepRow: View {
    let titleKey: String
    let done: Bool

    var body: some View {
        HStack(spacing: 10) {
            if done {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 16))
                    .foregroundColor(Theme.success)
            } else {
                ProgressView().scaleEffect(0.7).frame(width: 16, height: 16)
            }
            Text(L.t(titleKey))
                .font(.system(size: 14, weight: done ? .regular : .semibold))
                .foregroundColor(done ? Theme.onSurfaceVariant : Theme.onSurface)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Marka mavisi (#0066CC) — işlem ekranı halkaları ve "sırada ne var" ikonu.
private let brandBlue = Color(red: 0, green: 102 / 255, blue: 204 / 255)

/// Hafif gölgeli marka logosu; işlem ve başarı ekranları aynı görünümü paylaşır (Android `BrandLogoPainter`).
private struct BrandLogoImage: View {
    let height: CGFloat

    var body: some View {
        Image("logo")
            .resizable().scaledToFit()
            .frame(height: height)
            .shadow(color: Color(red: 15 / 255, green: 23 / 255, blue: 42 / 255).opacity(0.22), radius: 5, y: 6)
    }
}

/// İşlem ekranının ortasındaki marka logosu; arkasında iki soluk halka sırayla yayılıp kaybolur.
/// Logo kıpırdamaz — halkalar yalnız ekranın çalıştığını belli eder. Ölçüler Android
/// `BrandPulseView` ile aynı: logo 104pt yükseklik, halka çapı 112pt, ölçek 0.7→1.45,
/// opaklık 0.9→0, 2.4 sn, ikinci halka yarım tur geriden.
private struct BrandPulseLogo: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let period: Double = 2.4

    var body: some View {
        ZStack {
            if reduceMotion {
                Circle().fill(brandBlue.opacity(0.08)).frame(width: 112, height: 112)
            } else {
                TimelineView(.animation) { context in
                    let phase = context.date.timeIntervalSinceReferenceDate
                        .truncatingRemainder(dividingBy: Self.period) / Self.period
                    ZStack {
                        ring(phase)
                        ring((phase + 0.5).truncatingRemainder(dividingBy: 1))
                    }
                }
            }
            BrandLogoImage(height: 104)
        }
        .frame(width: 140, height: 140)
        .accessibilityHidden(true)
    }

    private func ring(_ phase: Double) -> some View {
        let t = Self.ease(phase)
        return Circle()
            .fill(brandBlue.opacity(0.16 * 0.9 * (1 - t)))
            .frame(width: 112, height: 112)
            .scaleEffect(0.7 + 0.75 * t)
    }

    /// cubic-bezier(0.2, 0.6, 0.3, 1) — Android `PathInterpolator` ile aynı eğri.
    private static func ease(_ x: Double) -> Double {
        let (x1, y1, x2, y2) = (0.2, 0.6, 0.3, 1.0)
        func bez(_ s: Double, _ a: Double, _ b: Double) -> Double {
            let u = 1 - s
            return 3 * u * u * s * a + 3 * u * s * s * b + s * s * s
        }
        // x(s) monoton; ikiye bölerek s'yi bul, sonra y(s).
        var lo = 0.0, hi = 1.0
        for _ in 0..<20 {
            let mid = (lo + hi) / 2
            if bez(mid, x1, x2) < x { lo = mid } else { hi = mid }
        }
        return bez((lo + hi) / 2, y1, y2)
    }
}

// MARK: - Başarı

struct SuccessStepView: View {
    let onHome: () -> Void

    var body: some View {
        VStack(spacing: 20) {
            Spacer()
            BrandSuccessLogo()
            Text(L.t("success_title"))
                .font(.system(size: 20, weight: .bold)).foregroundColor(Theme.onSurface)
                .multilineTextAlignment(.center).padding(.horizontal, 32)
            Text(L.t("success_desc"))
                .font(.system(size: 14)).foregroundColor(Theme.onSurfaceVariant)
                .multilineTextAlignment(.center).padding(.horizontal, 40)
            SuccessNextCard()
                .padding(.horizontal, 24).padding(.top, 8)
            Spacer()
            PrimaryGradientButton(title: L.t("btn_go_home"), action: onHome)
                .padding(.horizontal, 32).padding(.bottom, 28)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.background.ignoresSafeArea())
    }
}

/// Kart eklendi ekranının logosu: işlem ekranında dalgalanan aynı logo yerinde kalır, sağ altına yeşil
/// onay rozeti oturur ve tek bir yeşil halka bir kez yayılır. Ölçüler Android `BrandSuccessView` ile
/// aynı: 164pt kare, logo 120pt, rozet 40pt (merkezden +32/+40), rozet 0.45 sn, halka 0.1 sn gecikmeyle
/// 0.9 sn'de 0.8→1.35.
private struct BrandSuccessLogo: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var badgeShown = false
    @State private var ringDone = false

    var body: some View {
        ZStack {
            Circle()
                .stroke(Theme.success, lineWidth: 3)
                .frame(width: 109, height: 109)
                .scaleEffect(ringDone ? 1.35 : 0.8)
                .opacity(ringDone || reduceMotion ? 0 : 0.8)
            BrandLogoImage(height: 120)
            ZStack {
                Circle().fill(Theme.background).frame(width: 40, height: 40)
                    .shadow(color: Theme.success.opacity(0.35), radius: 4, y: 3)
                Circle().fill(Theme.success).frame(width: 34, height: 34)
                SuccessCheckShape()
                    .stroke(Color.white, style: StrokeStyle(lineWidth: 2.93, lineCap: .round, lineJoin: .round))
                    .frame(width: 22, height: 22)
            }
            .scaleEffect(badgeShown ? 1 : 0)
            .offset(x: 32, y: 40)
        }
        .frame(width: 164, height: 164)
        .accessibilityHidden(true)
        .onAppear {
            if reduceMotion {
                badgeShown = true
                ringDone = true
                return
            }
            withAnimation(.timingCurve(0.3, 1.6, 0.5, 1, duration: 0.45)) { badgeShown = true }
            withAnimation(.timingCurve(0.2, 0.6, 0.3, 1, duration: 0.9).delay(0.1)) { ringDone = true }
        }
    }
}

/// 24 birimlik ikon alanında M5,12.5 L9.5,17 L19,7.5 — Android rozetiyle aynı onay işareti.
private struct SuccessCheckShape: Shape {
    func path(in rect: CGRect) -> Path {
        let u = rect.width / 24
        var p = Path()
        p.move(to: CGPoint(x: rect.minX + 5 * u, y: rect.minY + 12.5 * u))
        p.addLine(to: CGPoint(x: rect.minX + 9.5 * u, y: rect.minY + 17 * u))
        p.addLine(to: CGPoint(x: rect.minX + 19 * u, y: rect.minY + 7.5 * u))
        return p
    }
}

/// "Sırada ne var?" — yeni kullanıcıya kart eklendikten sonraki adımı anlatır (Android `cardSuccessNext`).
private struct SuccessNextCard: View {
    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            ZStack {
                Circle().fill(brandBlue.opacity(0.10)).frame(width: 40, height: 40)
                Image(systemName: "qrcode").font(.system(size: 19, weight: .medium)).foregroundColor(brandBlue)
            }
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                Text(L.t("success_next_label"))
                    .font(.system(size: 10, weight: .medium)).tracking(0.8)
                    .foregroundColor(Theme.onSurfaceVariant)
                Text(Self.markdown(L.t("success_next_body")))
                    .font(.system(size: 14)).foregroundColor(Theme.onSurface)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 4)
                Text(L.t("success_next_privacy"))
                    .font(.system(size: 13)).foregroundColor(Theme.onSurfaceVariant)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 8)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(16)
        .background(Theme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .combine)
    }

    /// Metindeki **kalın** düğme adı (Android'de `<b>`).
    private static func markdown(_ s: String) -> AttributedString {
        (try? AttributedString(markdown: s)) ?? AttributedString(s)
    }
}

// MARK: - Başarısızlık

struct FailedStepView: View {
    let title: String
    let message: String
    /// Kullanıcı bunu cihaz Ayarlar'ından düzeltebiliyorsa "Ayarları Aç" birincil buton olur.
    var offersSettings: Bool = false
    /// Cihazdaki kart verisi okunamıyorsa tek çıkış yolu onu silmektir → "Sil" birincil buton olur
    /// (Android `LoginKeystoreError` diyaloğu paritesi). Kullanıcı aksi halde döngüde kalıyordu.
    var onReset: (() -> Void)? = nil
    let onClose: () -> Void

    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(spacing: 20) {
            Spacer()
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 60)).foregroundColor(Theme.error)
            Text(title).font(.system(size: 20, weight: .bold)).foregroundColor(Theme.onSurface)
                .multilineTextAlignment(.center).padding(.horizontal, 32)
            Text(message).font(.system(size: 14)).foregroundColor(Theme.onSurfaceVariant)
                .multilineTextAlignment(.center).padding(.horizontal, 32)
            Spacer()
            VStack(spacing: 12) {
                if offersSettings {
                    // iOS'ta passcode ekranına DOĞRUDAN link yok — `App-Prefs:` private API'dir ve
                    // App Store reddi sebebidir. Public API yalnız uygulamanın kendi Ayarlar
                    // sayfasını açabiliyor; kullanıcı oradan geri gidip kilidi tanımlıyor. Yine de
                    // uygulamadan elle çıkmaktan iyi. (Android tarafı kurulum ekranını doğrudan açar.)
                    PrimaryGradientButton(title: L.t("btn_open_settings")) {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }
                }
                if let onReset {
                    PrimaryGradientButton(title: L.t("btn_delete"), action: onReset)
                }
                Button(action: onClose) {
                    Text(L.t("btn_close"))
                        .font(.system(size: 16, weight: .semibold)).foregroundColor(Theme.themePrimary)
                        .frame(maxWidth: .infinity).frame(height: 52)
                        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.themePrimary, lineWidth: 1.5))
                }
            }
            .padding(.horizontal, 32).padding(.bottom, 28)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.background.ignoresSafeArea())
    }
}
