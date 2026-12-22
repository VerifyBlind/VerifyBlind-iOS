import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Login (QR nonce) akışı — Android `MainViewModel.fetchPartnerInfo` + `completeLogin` portu.
/// QR tara → partner bilgisi → consent → login-handshake → ticket'i nonce ile sar → POST login.
@MainActor
final class LoginViewModel: ObservableObject {

    enum Step: Equatable {
        case scanning
        case loadingPartner
        case consent
        /// Canlı yüz karesi toplanıyor — bilet FaceRefJpegB64 taşıyorsa (yani demo değilse)
        /// `processing`'den ÖNCE gelir. Girişte jest yoktur, ekran ~2 saniyede kapanır.
        case faceCapture
        /// Yüz eşleşmedi, sunucu aynı QR'ı yeniden açtı: kişi yeniden dener ya da vazgeçer.
        case faceRetry(message: String)
        /// Kart yok: istek iptal edilmez, kart eklenince aynı istekle devam edilir.
        case needsCard
        case processing
        case success
        case rejected
        /// `offersReset`: cihazdaki kart verisi okunamıyor — tek çıkış yolu onu silmek. Hata
        /// ekranı buna göre "Sil" butonu gösterir (Android `LoginKeystoreError` paritesi).
        /// (Swift enum case'lerinde varsayılan değer olamaz; varsayılanı `fail(...)` taşır.)
        case failed(title: String, message: String, offersReset: Bool)
    }

    @Published var step: Step = .scanning
    @Published var partnerInfo: PartnerInfoResponse?

    private(set) var nonce: String = ""
    private var pkHash: String?
    /// QR/bağlantının ham hâli — kart eklenince aynı istekle devam etmek için.
    private(set) var rawPayload: String?
    /// Aynı QR ile kalan yeniden deneme; relay QR başına üç gönderime izin veriyor.
    private var faceRetriesLeft = 2

    /// App-to-app deeplink akışı mı (true → geri-dönüş URL'i onurlandırılır).
    let isDeepLink: Bool
    /// Deeplink'teki geri-dönüş URL'i (ör. "verifyblinddemo://callback"). Yalnız isDeepLink'te kullanılır.
    private var returnUrl: String?
    /// Partner-info'dan gelen kayıtlı return şeması — return URL doğrulaması için (fail-closed).
    private var partnerAppReturnScheme: String?
    /// Terminal duruma (success/reject/fail) ulaşıldı mı — akış kapanırken çift-iptali önler (Item 3b).
    private var terminal = false

    /// `initialPayload` (deep-link URL) verilirse QR taramayı atla, doğrudan o nonce ile başla.
    init(initialPayload: String? = nil) {
        // Yüz adımı gelebilir: model arka planda şimdiden yüklensin (QR + onay adımları örter).
        FaceEmbedder.preload()
        isDeepLink = (initialPayload != nil)
        if let initialPayload {
            step = .loadingPartner   // kamera adımı gösterilmesin
            onQr(initialPayload)
        }
    }

    // MARK: - QR

    func onQr(_ payload: String) {
        guard let parsed = QRPayloadParser.parse(payload) else {
            fail(title: L.t("invalid_request"), message: L.t("invalid_qr"), error: nil)
            return
        }
        rawPayload = payload
        nonce = parsed.nonce
        pkHash = parsed.pkHash
        returnUrl = parsed.returnUrl
        step = .loadingPartner
        Task { await fetchPartner() }
    }

    private func fetchPartner() async {
        guard TicketStore.hasTicket else {
            // İstek iptal edilmez: kişi kartını ekler, doğrudan site onayına geçer (Android paritesi).
            // `terminal`: akış kapanırken nonce iptal edilmesin.
            terminal = true
            step = .needsCard
            return
        }
        do {
            let info = try await VerifyAPI.shared.partnerInfo(nonce: nonce)
            PartnerManager.save(PartnerItem(
                partnerId: info.partnerId, name: info.name, logoUrl: info.logoUrl,
                logoBase64: info.logoBase64, timestamp: Int64(Date().timeIntervalSince1970 * 1000)
            ))
            partnerInfo = info
            partnerAppReturnScheme = info.appReturnScheme // app-return doğrulaması için kayıtlı şema
            step = .consent
        } catch {
            fail(title: L.t(titleKey(for: error, fallback: "error_partner_title")),
                 message: UserFacingError.message(for: error),
                 error: error)
        }
    }

    /// Başlığı mesajın sebebiyle hizalar: sunucu 5xx verdiyse akış başlığı ("Doğrulama Başarısız")
    /// yerine "Hizmet Geçici Olarak Kullanılamıyor" gösterilir (Android paritesi).
    private func titleKey(for error: Error, fallback: String) -> String {
        if let key = (error as? APIClientError)?.suggestedTitleKey { return key }
        // Taşıma hatası akışın kendi başlığını hak etmez: sorun kullanıcının bağlantısında,
        // "Giriş Başarısız" başlığı kullanıcıya kendi yaptığı bir şeyin bozulduğunu düşündürüyor.
        if NetworkStatus.isTransportFailure(error) { return "connection_error_title" }
        return fallback
    }

    // MARK: - Consent

    func approve() {
        step = .processing
        Task { await completeLogin() }
    }

    /// Yüz eşleşmedi ekranından yeniden deneme.
    func retryFace() {
        pendingFaceProof = nil
        step = .faceCapture
    }

    func reject() {
        terminal = true
        Task { await cancelPop() }
        step = .rejected
    }

    // MARK: - App-to-app geri dönüş + iptal (Item 2b / Item 3b)

    /// Deeplink app-return: return URL'in şeması partner'ın kayıtlı şemasıyla eşleşirse (fail-closed →
    /// açık-yönlendirme önlemi) return URL'i nonce+status ile açar → partner uygulaması öne gelir.
    @discardableResult
    func openReturnIfValid(status: String) -> Bool {
        guard isDeepLink,
              let ret = returnUrl, !ret.isEmpty,
              let registered = partnerAppReturnScheme, !registered.isEmpty,
              var comps = URLComponents(string: ret)
        else { return false }
        guard let scheme = comps.scheme, scheme.caseInsensitiveCompare(registered) == .orderedSame else {
            // Koruma doğru çalıştı (fail-closed); bu bir kod arızası değil, partnerin kayıtlı şeması
            // ile gönderdiği return URL uyuşmuyor → warning (Android `openPartnerReturnIfValid` paritesi).
            Log.warning("Return şeması kayıtlı şemayla uyuşmuyor: '\(comps.scheme ?? "")' != '\(registered)' — açılmadı",
                        category: .flow)
            return false
        }

        var items = comps.queryItems ?? []
        if !nonce.isEmpty { items.append(URLQueryItem(name: "nonce", value: nonce)) }
        items.append(URLQueryItem(name: "status", value: status))
        comps.queryItems = items
        guard let url = comps.url else { return false }
        #if canImport(UIKit)
        UIApplication.shared.open(url)
        #endif
        return true
    }

    /// Login akışı terminal duruma ulaşmadan kapatıldıysa (kullanıcı vazgeçti) nonce'u iptal et →
    /// partner poll'u anında "cancelled" alır, "lütfen bekleyiniz"de takılmaz (Item 3b).
    func onFlowDismissed() {
        guard !terminal, !nonce.isEmpty else { return }
        terminal = true
        Task { await cancelPop() }
    }

    // MARK: - Login finalize

    /// Canlı yüz adımı bittiğinde `completeLogin` bu kareyle devam eder. nil = adım hiç
    /// gerekmedi (demo bileti) — kare toplanamadıysa akış buraya HİÇ dönmez, iptal edilir.
    private var pendingFaceProof: LoginFaceProof?
    /// Yüz adımına girerken saklanan kripto çıktıları: ikinci bir biyometrik prompt açmamak için.
    private var pendingTicketJson: String?
    private var pendingUserSig: String?
    private var pendingSigTs: Int64 = 0
    /// Bilete mühürlü yüz referansı — canlı yüz ekranındaki % göstergesi için.
    /// Cihazdan DIŞARI çıkmaz; gerçek karşılaştırma enclave'de mühürlü biletin kopyasıyla yapılır.
    private(set) var pendingFaceRef: String?

    /// Canlı yüz ekranı kareyi (ve tek hareketin kanıtını) verdi → giriş gönderilebilir.
    func faceCaptured(selfiePNG: Data, cropJPEG: Data, metrics: DeviceFrameMetrics?,
                      moveProof: ChoreographyProof? = nil) {
        pendingFaceProof = LoginFaceProof(
            userSelfie: selfiePNG.base64EncodedString(),
            antiSpoofCrop: cropJPEG.base64EncodedString(),
            deviceMetrics: metrics,
            choreographyProof: moveProof)
        step = .processing
        Task { await sendLogin() }
    }

    /// Kare alınamadı veya kullanıcı vazgeçti → giriş GÖNDERİLMEZ (fail-closed: "ölçemedik" asla
    /// "geçti" değildir). Nonce'u `fail` iptal eder.
    func faceCaptureCancelled(moveFailed: Bool = false) {
        clearPendingLoginState()
        fail(title: L.t("login_face_cancelled_title"),
             message: L.t(moveFailed ? "login_face_move_failed_message" : "login_face_cancelled_message"),
             error: nil)
    }

    private func clearPendingLoginState() {
        pendingFaceRef = nil
        pendingFaceProof = nil
        pendingTicketJson = nil
        pendingUserSig = nil
        pendingSigTs = 0
    }

    private func completeLogin() async {
        do {
            // Holder-of-key (Y-4): bu login'e özgü mesaj — enclave UserPubKey ile doğrular.
            // Kanonik form Android/enclave ile BYTE-BYTE aynı olmalı: "VBLOK1|{nonce}|{pk_hash}|{ts}".
            let sigTs = Int64(Date().timeIntervalSince1970)
            let hokMessage = "VBLOK1|\(nonce)|\(pkHash ?? "")|\(sigTs)"
            // TEK biyometrik promptla decrypt + imza.
            let (signedTicketJson, userSig) = try await TicketStore.decryptSignedTicketAndSign(
                message: hokMessage, reason: L.t("biometric_subtitle_decrypt"))

            pendingTicketJson = signedTicketJson
            pendingUserSig = userSig
            pendingSigTs = sigTs

            // CANLI YÜZ ADIMI. Buraya kadarki her şey TELEFONUN meşru olduğunu kanıtlar (bilet,
            // holder-of-key imzası, cihaz kilidi) — hiçbiri telefonu TUTAN kişiyi kanıtlamaz.
            // Karar biletin kendi FaceRefJpegB64 alanına bakar; demo biletlerin referansı yapısal
            // olarak boş olduğu için demo akışı kamerayı hiç görmez ve UI test pilotu çalışır.
            if LoginWrapperBuilder.needsLiveFace(signedTicketJson: signedTicketJson) {
                pendingFaceRef = LoginWrapperBuilder.faceRef(signedTicketJson: signedTicketJson)
                step = .faceCapture   // devamı `faceCaptured` / `faceCaptureCancelled`
                return
            }
            await sendLogin()
        } catch {
            await handleLoginError(error)
        }
    }

    /// Kripto hazır (+ gerekiyorsa canlı yüz karesi de) → isteği gönder.
    private func sendLogin() async {
        do {
            guard let signedTicketJson = pendingTicketJson,
                  let userSig = pendingUserSig else {
                fail(title: L.t("login_failed_title"),
                     message: L.t("login_failed_title"), error: nil)
                return
            }
            let sigTs = pendingSigTs
            let enclavePubKey = try await HandshakeService.shared.ensureLoginHandshake()
            let wrapper = try LoginWrapperBuilder.build(
                signedTicketJson: signedTicketJson, nonce: nonce, pkHash: pkHash,
                faceProof: pendingFaceProof)

            let (aesBlob, aesKey) = try CryptoUtils.aesEncrypt(wrapper)
            let encKey = try CryptoUtils.rsaEncrypt(aesKey, publicKeyBase64: enclavePubKey)
            let hybrid = HybridContent(encKey: encKey, blob: aesBlob)
            let hybridJson = String(decoding: try JSONEncoder().encode(hybrid), as: UTF8.self)

            let req = LoginRequest(encrSignedTicket: hybridJson, nonce: nonce, userSignature: userSig, userSigTs: sigTs)
            try await VerifyAPI.shared.login(req)

            recordHistory()
            terminal = true
            clearPendingLoginState()
            step = .success
        } catch {
            // Yüz eşleşmediyse relay aynı QR'ı açıyor (X-Login-Retry). Hak bittiyse sunucu
            // QR_ALREADY_USED der ve akış normal hata yolundan biter.
            if case let APIClientError.http(_, body) = error, body?.errorCode == "ERR_LOGIN_FACE_MISMATCH",
               pendingFaceRef != nil, faceRetriesLeft > 0 {
                faceRetriesLeft -= 1
                step = .faceRetry(message: UserFacingError.message(for: error))
                return
            }
            await handleLoginError(error)
        }
    }

    /// İki giriş aşamasının (kripto hazırlığı + gönderim) ORTAK hata yolu. Ayrı tutulmalı: aşama
    /// bölünmesi hata davranışını değiştirmemeli — kullanıcı hangi adımda düştüğünü bilmez.
    private func handleLoginError(_ error: Error) async {
        clearPendingLoginState()
        if BiometricErrorClass.isCancellation(error) {
            // Kullanıcı Face ID/Touch ID promptunu kapattı → arıza değil.
            fail(title: L.t("biometric_cancelled_title"),
                 message: L.t("biometric_cancelled_message"),
                 error: error)
            return
        }
        if case let APIClientError.http(_, body) = error, body?.errorCode == "ERR_TICKET_REVOKED" {
            // Ticket sunucu tarafında iptal edildi → yerel kaydı sil. Akış kapanınca RootView'in
            // onDismiss'i AppState.refresh() çağırır → kayıtsız (kimlik ekleme) durumuna dönülür.
            //
            // SecureStore da temizlenir (Android `clearTicket` paritesi): yalnız ticket silinince
            // `SecureStore.getCardId()` iptal edilmiş kartı döndürmeye devam ediyor, geçmiş filtresi
            // o kartın kayıtlarını göstermeyi sürdürüyor ve `AppState.currentCardId` dolu kalıyordu
            // (parite denetimi 2026-09-03, O-4). Kullanıcı anahtarı BİLEREK silinmez — iptalde
            // anahtarı silmemek iki platformda da ortak davranış, ayrı bir karar.
            TicketStore.clear()
            SecureStore.clear()
            fail(title: L.t("ticket_revoked_title"),
                 message: body?.error ?? L.t("ticket_revoked_message"),
                 error: nil)
            return
        }
        // Cihazdaki anahtar/ticket okunamıyorsa jenerik "Giriş başarısız" kullanıcıyı döngüde
        // bırakıyordu: her deneme aynı hatayla bitiyor, tek çıkış yolu olan "Verilerimi Sil"i
        // kendisi bulmak zorunda kalıyordu. Android bu durumda doğrudan silmeyi öneriyor.
        if isUnrecoverableKeyMaterial(error) {
            Log.warning("Kart verisi okunamıyor → temizleme öneriliyor: \(error)", category: .flow)
            fail(title: L.t("security_error_title"),
                 message: L.t("keystore_error_message"),
                 error: nil,
                 offersReset: true)
            return
        }
        fail(title: L.t(titleKey(for: error, fallback: "login_failed_title")),
             message: UserFacingError.message(for: error),
             error: error)
    }

    /// Cihazdaki kripto materyali kalıcı olarak kullanılamaz mı — yani tekrar denemek çare olmaz mı?
    ///
    /// İptaller ve geçici biyometrik hatalar BURAYA GİRMEZ: onlarda kullanıcı tekrar deneyebilir ve
    /// veriyi silmeyi önermek gereksiz veri kaybına yol açar.
    private func isUnrecoverableKeyMaterial(_ error: Error) -> Bool {
        if error is TicketStoreError { return true }
        guard let keychain = error as? KeychainKeyStoreError else { return false }
        switch keychain {
        case .keyNotFound, .fetchFailed, .publicKeyExtractionFailed, .generationFailed:
            return true
        case .authCancelled, .authFailed:
            return false   // kullanıcı/donanım kaynaklı, tekrar denenebilir
        }
    }

    /// "Sil" — bozuk kart verisini temizler; kullanıcı yeniden kayıt olabilir.
    /// Android `MainActivity` `LoginKeystoreError` diyaloğunun pozitif butonuyla aynı iş.
    func resetCardData() {
        TicketStore.clear()
        SecureStore.clear()
        KeychainKeyStore.deleteUserKey()
        Log.info("Okunamayan kart verisi kullanıcı onayıyla temizlendi", category: .flow)
    }

    private func recordHistory() {
        let partnerName = partnerInfo?.name
        let desc = partnerName != nil ? (L.t("history_partner_prefix") + partnerName!) : L.t("history_qr_login")
        HistoryRepository.shared.insert(
            title: L.t("history_identity_shared_title"),   // "Doğrulama Tamamlandı" — yasak kelime DEĞİL
            description: desc,
            status: 1,
            actionType: .sharedIdentity,
            nonce: nonce,
            personId: SecureStore.getPersonId() ?? "",
            cardId: SecureStore.getCardId() ?? "",
            partnerId: partnerInfo?.partnerId
        )
    }

    private func cancelPop(reason: String? = nil) async {
        do { try await VerifyAPI.shared.cancelPop(PopCancelRequest(nonce: nonce, reason: reason)) }
        catch { Log.warning("cancelPop başarısız (yok sayıldı)", error: error, category: .flow) }
    }

    private func fail(title: String, message: String, error: Error?, offersReset: Bool = false) {
        // Seviye hatanın türünden gelir (geçersiz QR/kart yok/ağ/biyometrik iptal = warning/info, gerçek arıza = error).
        Log.failure(error != nil ? "Login başarısız: \(title)" : "Login başarısız: \(title) — \(message)",
                    error: error, category: .flow)
        // Site "lütfen bekleyiniz"de kalmasın (Android `finishDeepLinkFlowOrUpdateUi` paritesi).
        // 424 (PARTNER_CALLBACK_FAILED) hariç: doğrulama geçti, sonuç sunucuda; iptal onu bozar.
        var callbackFailed = false
        if let apiError = error as? APIClientError, case .http(424, _) = apiError { callbackFailed = true }
        if !terminal, !nonce.isEmpty, !callbackFailed {
            Task { await cancelPop() }
        }
        terminal = true
        step = .failed(title: title, message: message, offersReset: offersReset)
    }
}
