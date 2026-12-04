import Foundation
import CryptoKit
import Security
import Observation
import WebKit
import LocalAuthentication

/// A saved payment card. The security code (CVC) is never kept: you type it each time, as with Safari and Chrome.
struct SavedCard: Codable, Identifiable, Hashable {
    var id = UUID()
    var nickname = ""
    var name = ""
    var number = ""
    /// 1–12, and the full year (2028).
    var expMonth = 0
    var expYear = 0
    var created = Date()
    var lastUsed: Date?

    var digits: String { number.filter(\.isNumber) }
    var last4: String { String(digits.suffix(4)) }
    var brand: String { Self.brand(of: digits) }
    var expiry: String { expMonth > 0 && expYear > 0 ? String(format: "%02d/%02d", expMonth, expYear % 100) : "" }
    /// "Visa •••• 4242", or its nickname.
    var title: String { nickname.isEmpty ? "\(brand) •••• \(last4)" : "\(nickname) •••• \(last4)" }

    static func brand(of digits: String) -> String {
        let two = Int(digits.prefix(2)) ?? 0, four = Int(digits.prefix(4)) ?? 0
        if digits.hasPrefix("4") { return "Visa" }
        if (51...55).contains(two) || (2221...2720).contains(four) { return "Mastercard" }
        if two == 34 || two == 37 { return "American Express" }
        if digits.hasPrefix("6011") || digits.hasPrefix("65") { return "Discover" }
        if two == 35 { return "JCB" }
        if ["50", "56", "57", "58", "63", "67"].contains(String(digits.prefix(2))) { return "Maestro" }
        return "Card"
    }

    /// A real card number: 12–19 digits that pass the Luhn check.
    static func isValid(_ digits: String) -> Bool {
        guard (12...19).contains(digits.count), digits.allSatisfy(\.isNumber) else { return false }
        var sum = 0
        for (index, character) in digits.reversed().enumerated() {
            var value = character.wholeNumberValue ?? 0
            if index % 2 == 1 { value *= 2; if value > 9 { value -= 9 } }
            sum += value
        }
        return sum % 10 == 0
    }
}

/// A saved address (for delivery and billing forms), with the name, email and phone that usually go with it.
struct SavedAddress: Codable, Identifiable, Hashable {
    var id = UUID()
    var name = ""
    var organization = ""
    var line1 = ""
    var line2 = ""
    var city = ""
    var region = ""
    var postcode = ""
    var country = ""
    var email = ""
    var phone = ""
    var created = Date()
    var lastUsed: Date?

    /// "Ben Goodwin, 48 Lennox Gardens".
    var title: String { [name, line1].filter { !$0.isEmpty }.joined(separator: ", ") }
    var detail: String { [city, postcode].filter { !$0.isEmpty }.joined(separator: " ") }
    var isEmpty: Bool { line1.isEmpty && postcode.isEmpty }

    /// The same place (so a form sent again doesn't offer to save it twice).
    func sameAs(_ other: SavedAddress) -> Bool {
        func key(_ text: String) -> String { text.lowercased().filter { $0.isLetter || $0.isNumber } }
        return key(line1) == key(other.line1) && key(postcode) == key(other.postcode)
    }
}

/// A card or address a form just sent, waiting for "Save?".
struct PendingAutofill: Identifiable, Equatable {
    enum Item: Equatable { case card(SavedCard), address(SavedAddress) }
    let id = UUID()
    let tabID: UUID
    let item: Item
    let isUpdate: Bool

    var question: String {
        switch item {
        case .card: isUpdate ? "Update saved card?" : "Save card?"
        case .address: isUpdate ? "Update saved address?" : "Save address?"
        }
    }
    var summary: String {
        switch item {
        case .card(let card): [card.title, card.expiry].filter { !$0.isEmpty }.joined(separator: " · ")
        case .address(let address): [address.title, address.detail].filter { !$0.isEmpty }.joined(separator: ", ")
        }
    }
}

/// Saved cards and addresses, for filling in checkout and delivery forms. Kept on this device only, in one AES-GCM
/// encrypted file whose key is in the Keychain (like passwords). Demo runs never read or write them.
@MainActor @Observable
final class AutofillStore {
    private(set) var cards: [SavedCard] = []
    private(set) var addresses: [SavedAddress] = []
    /// A file exists but couldn't be opened: saving is refused so it's never overwritten.
    private(set) var isLocked = false

    @ObservationIgnored private var loaded = false
    @ObservationIgnored private var key: SymmetricKey?
    private static let service = "com.local.dew.autofill"
    private static let isDemo = UserDefaults.standard.bool(forKey: "DewDemo")

    private struct Saved: Codable {
        var cards: [SavedCard]
        var addresses: [SavedAddress]
    }

    private static var fileURL: URL {
        let directory = URL.applicationSupportDirectory.appending(path: "Dew", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appending(path: "autofill.dat")
    }

    func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        guard !Self.isDemo, let data = try? Data(contentsOf: Self.fileURL) else { return }
        guard let key = encryptionKey(create: false),
              let box = try? AES.GCM.SealedBox(combined: data),
              let plain = try? AES.GCM.open(box, using: key),
              let saved = try? JSONDecoder().decode(Saved.self, from: plain) else {
            isLocked = true
            return
        }
        cards = saved.cards
        addresses = saved.addresses
    }

    var sortedCards: [SavedCard] { loadIfNeeded(); return cards.sorted { ($0.lastUsed ?? $0.created) > ($1.lastUsed ?? $1.created) } }
    var sortedAddresses: [SavedAddress] { loadIfNeeded(); return addresses.sorted { ($0.lastUsed ?? $0.created) > ($1.lastUsed ?? $1.created) } }

    /// `fromForm`: sent by a page, so blanks the page didn't ask for keep what's saved (the editor saves as it is).
    func save(_ card: SavedCard, fromForm: Bool = false) {
        loadIfNeeded()
        if let index = cards.firstIndex(where: { $0.id == card.id || $0.digits == card.digits }) {
            var updated = card
            updated.id = cards[index].id
            updated.created = cards[index].created
            if fromForm {
                if updated.nickname.isEmpty { updated.nickname = cards[index].nickname }
                if updated.name.isEmpty { updated.name = cards[index].name }
                if updated.expMonth == 0 { updated.expMonth = cards[index].expMonth; updated.expYear = cards[index].expYear }
            }
            cards[index] = updated
        } else {
            cards.append(card)
        }
        persist()
    }

    func save(_ address: SavedAddress, fromForm: Bool = false) {
        loadIfNeeded()
        if let index = addresses.firstIndex(where: { $0.id == address.id || $0.sameAs(address) }) {
            var updated = address
            updated.id = addresses[index].id
            updated.created = addresses[index].created
            // A form that didn't ask for everything doesn't wipe what's saved.
            let old = fromForm ? addresses[index] : updated
            if updated.name.isEmpty { updated.name = old.name }
            if updated.organization.isEmpty { updated.organization = old.organization }
            if updated.line2.isEmpty { updated.line2 = old.line2 }
            if updated.city.isEmpty { updated.city = old.city }
            if updated.region.isEmpty { updated.region = old.region }
            if updated.country.isEmpty { updated.country = old.country }
            if updated.email.isEmpty { updated.email = old.email }
            if updated.phone.isEmpty { updated.phone = old.phone }
            addresses[index] = updated
        } else {
            addresses.append(address)
        }
        persist()
    }

    func delete(_ card: SavedCard) { cards.removeAll { $0.id == card.id }; persist() }
    func delete(_ address: SavedAddress) { addresses.removeAll { $0.id == address.id }; persist() }

    func markUsed(card id: UUID) {
        guard let index = cards.firstIndex(where: { $0.id == id }) else { return }
        cards[index].lastUsed = .now
        persist()
    }

    func markUsed(address id: UUID) {
        guard let index = addresses.firstIndex(where: { $0.id == id }) else { return }
        addresses[index].lastUsed = .now
        persist()
    }

    /// Whether a sent card is new, or changes a saved one (nil: already saved as it is).
    func isNew(_ card: SavedCard) -> (new: Bool, update: Bool)? {
        loadIfNeeded()
        guard let existing = cards.first(where: { $0.digits == card.digits }) else { return (true, false) }
        let changed = (card.expMonth > 0 && card.expMonth != existing.expMonth) || (card.expYear > 0 && card.expYear != existing.expYear)
            || (!card.name.isEmpty && card.name != existing.name)
        return changed ? (false, true) : nil
    }

    func isNew(_ address: SavedAddress) -> (new: Bool, update: Bool)? {
        loadIfNeeded()
        guard let existing = addresses.first(where: { $0.sameAs(address) }) else { return (true, false) }
        let changed = [(address.name, existing.name), (address.email, existing.email), (address.phone, existing.phone),
                       (address.city, existing.city), (address.line2, existing.line2)].contains { !$0.isEmpty && $0 != $1 }
        return changed ? (false, true) : nil
    }

    /// Asks for Touch ID, Face ID or the device passcode (before a card's number is filled or shown).
    static func confirmOwner(_ reason: String) async -> Bool {
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else { return false }
        return (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) ?? false
    }

    // MARK: Storage

    private func persist() {
        guard !Self.isDemo, !isLocked, let key = encryptionKey(create: true),
              let data = try? JSONEncoder().encode(Saved(cards: cards, addresses: addresses)),
              let sealed = try? AES.GCM.seal(data, using: key).combined else { return }
        try? sealed.write(to: Self.fileURL, options: [.atomic, .completeFileProtection])
    }

    private func encryptionKey(create: Bool) -> SymmetricKey? {
        if let key { return key }
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: Self.service,
                                    kSecAttrAccount as String: "encryption-key", kSecReturnData as String: true]
        var result: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data {
            key = SymmetricKey(data: data)
            return key
        }
        guard create else { return nil }
        let newKey = SymmetricKey(size: .bits256)
        var add: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: Self.service,
                                  kSecAttrAccount as String: "encryption-key", kSecAttrLabel as String: "Dew Cards & Addresses",
                                  kSecValueData as String: newKey.withUnsafeBytes { Data($0) }]
        #if os(iOS)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        #endif
        guard SecItemAdd(add as CFDictionary, nil) == errSecSuccess else { return nil }
        key = newKey
        return newKey
    }
}

// MARK: - Filling forms

/// Finds card and address fields (in the page and in payment providers' frames, like Stripe's), offers saved ones
/// in a list under the field, fills the whole form when one is picked, and reports sent forms so new cards and
/// addresses can be saved. Runs in Dew's own JS world, which page scripts can't see or talk to. Card numbers only
/// reach the page after Touch ID / Face ID, and only into the frame the card was picked in.
@MainActor
final class FormAutofillHandler: NSObject, WKScriptMessageHandler {
    static let name = "dewForms"
    private weak var store: BrowserStore?

    init(store: BrowserStore) { self.store = store }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let store, let webView = message.webView, let tab = store.tab(for: webView),
              let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
        let origin = message.frameInfo.securityOrigin
        guard origin.protocol == "https" || PasswordStore.isLocal(origin.host) else { return }
        let frame = message.frameInfo
        let autofill = store.autofill

        switch type {
        case "request":
            // What there is to offer (titles only: card numbers stay here until one is picked).
            let cards = autofill.sortedCards.map { ["id": $0.id.uuidString, "title": $0.title,
                                                    "detail": [$0.name, $0.expiry].filter { !$0.isEmpty }.joined(separator: " · ")] }
            let addresses = autofill.sortedAddresses.map { ["id": $0.id.uuidString, "title": $0.title, "detail": $0.detail] }
            Task { _ = try? await webView.callAsyncJavaScript("window.__dewSetFormItems && window.__dewSetFormItems(c, a)",
                                                               arguments: ["c": cards, "a": addresses], in: frame, contentWorld: .defaultClient) }
        case "choose":
            guard let id = (body["id"] as? String).flatMap(UUID.init(uuidString:)) else { return }
            if body["kind"] as? String == "card", let card = autofill.cards.first(where: { $0.id == id }) {
                Task {
                    guard await AutofillStore.confirmOwner("fill in your card") else { return }
                    let values: [String: Any] = ["ccNumber": card.digits, "ccName": card.name, "ccMonth": card.expMonth,
                                                 "ccYear": card.expYear]
                    _ = try? await webView.callAsyncJavaScript("window.__dewFillForm && window.__dewFillForm(v)",
                                                               arguments: ["v": values], in: frame, contentWorld: .defaultClient)
                    autofill.markUsed(card: card.id)
                }
            } else if let address = autofill.addresses.first(where: { $0.id == id }) {
                let names = address.name.split(separator: " ")
                let values: [String: Any] = [
                    "name": address.name, "given": names.first.map(String.init) ?? "",
                    "family": names.count > 1 ? names.dropFirst().joined(separator: " ") : "",
                    "org": address.organization, "line1": address.line1, "line2": address.line2, "city": address.city,
                    "region": address.region, "postcode": address.postcode, "country": address.country,
                    "countryCode": Self.regionCode(for: address.country) ?? "", "email": address.email, "tel": address.phone,
                ]
                Task {
                    _ = try? await webView.callAsyncJavaScript("window.__dewFillForm && window.__dewFillForm(v)",
                                                               arguments: ["v": values], in: frame, contentWorld: .defaultClient)
                    autofill.markUsed(address: address.id)
                }
            }
        case "manage":
            store.openSettings("autofill")
        case "submit":
            // Private browsing never offers to save.
            guard !store.isPrivate(tab.spaceID) else { return }
            if let sent = body["card"] as? [String: Any], let card = Self.card(from: sent),
               let decision = autofill.isNew(card) {
                store.pendingAutofill = PendingAutofill(tabID: tab.id, item: .card(card), isUpdate: decision.update)
            } else if message.frameInfo.isMainFrame, let sent = body["address"] as? [String: Any],
                      let address = Self.address(from: sent), let decision = autofill.isNew(address) {
                store.pendingAutofill = PendingAutofill(tabID: tab.id, item: .address(address), isUpdate: decision.update)
            }
        default:
            break
        }
    }

    private static func card(from sent: [String: Any]) -> SavedCard? {
        let digits = (sent["number"] as? String ?? "").filter(\.isNumber)
        guard SavedCard.isValid(digits) else { return nil }
        var card = SavedCard(name: (sent["name"] as? String ?? "").trimmingCharacters(in: .whitespaces), number: digits)
        var month = Int(sent["month"] as? String ?? "") ?? 0
        var year = Int(sent["year"] as? String ?? "") ?? 0
        // "08/28", "08 / 2028", "0828"
        let expiry = (sent["exp"] as? String ?? "").filter { $0.isNumber || $0 == "/" }
        if month == 0 || year == 0, !expiry.isEmpty {
            let parts = expiry.contains("/") ? expiry.split(separator: "/").map(String.init)
                : [String(expiry.prefix(2)), String(expiry.dropFirst(2))]
            if parts.count == 2 {
                if month == 0 { month = Int(parts[0]) ?? 0 }
                if year == 0 { year = Int(parts[1]) ?? 0 }
            }
        }
        if year > 0, year < 100 { year += 2000 }
        if (1...12).contains(month) { card.expMonth = month }
        if (2000...2100).contains(year) { card.expYear = year }
        return card
    }

    private static func address(from sent: [String: Any]) -> SavedAddress? {
        func value(_ key: String) -> String { (sent[key] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        var address = SavedAddress()
        address.name = value("name").isEmpty ? [value("given"), value("family")].filter { !$0.isEmpty }.joined(separator: " ") : value("name")
        address.organization = value("org")
        address.line1 = value("line1")
        address.line2 = value("line2")
        if address.line1.isEmpty {   // one "street address" box: its first line, and the rest
            let lines = value("street").split(whereSeparator: \.isNewline).map(String.init)
            address.line1 = lines.first ?? ""
            address.line2 = lines.dropFirst().joined(separator: ", ")
        }
        address.city = value("city")
        address.region = value("region")
        address.postcode = value("postcode")
        address.country = value("country")
        address.email = value("email")
        address.phone = value("tel")
        // Enough to be a real address worth keeping.
        guard !address.line1.isEmpty, !address.postcode.isEmpty || !address.city.isEmpty else { return nil }
        return address
    }

    /// "United Kingdom" → "GB" (forms' country lists often use codes).
    static func regionCode(for country: String) -> String? {
        let name = country.trimmingCharacters(in: .whitespaces).lowercased()
        guard !name.isEmpty else { return nil }
        if name.count == 2 { return name.uppercased() }
        if ["uk", "great britain", "england", "scotland", "wales", "northern ireland"].contains(name) { return "GB" }
        if ["usa", "us", "united states of america", "america"].contains(name) { return "US" }
        let english = Locale(identifier: "en_GB")
        return Locale.Region.isoRegions.first { region in
            [english, Locale.current].contains { $0.localizedString(forRegionCode: region.identifier)?.lowercased() == name }
        }?.identifier
    }

    static let script = #"""
    (() => {
      if (window.__dewFormsReady) return;
      window.__dewFormsReady = true;
      const handler = window.webkit.messageHandlers.dewForms;
      const visible = (el) => el && !el.disabled && el.getClientRects().length > 0;
      const skip = ['password', 'hidden', 'checkbox', 'radio', 'submit', 'button', 'file', 'search', 'image', 'reset', 'range', 'color', 'date'];
      const words = (el) => {
        const label = (el.labels && el.labels[0] && el.labels[0].textContent) || (el.closest('label') || {}).textContent || '';
        return [el.name, el.id, el.placeholder, el.getAttribute('aria-label'), el.getAttribute('data-elements-stable-field-name'), label]
          .filter(Boolean).join(' ').toLowerCase();
      };
      const byAutocomplete = {
        'cc-number': 'ccNumber', 'cc-name': 'ccName', 'cc-exp': 'ccExp', 'cc-exp-month': 'ccMonth', 'cc-exp-year': 'ccYear',
        'cc-csc': 'ccCSC', 'name': 'name', 'given-name': 'given', 'family-name': 'family', 'organization': 'org',
        'street-address': 'street', 'address-line1': 'line1', 'address-line2': 'line2', 'address-line3': 'line2',
        'address-level2': 'city', 'address-level1': 'region', 'postal-code': 'postcode', 'country': 'country',
        'country-name': 'country', 'email': 'email', 'tel': 'tel', 'tel-national': 'tel',
      };
      const rules = [
        ['ccCSC', /\b(cvc|cvv|csc|cvn)|security.?code|card.?code|verification/],
        ['ccNumber', /card.?(number|no\b|num)|cc.?(number|num)|cardnumber|credit.?card|debit.?card|\bpan\b/],
        ['ccName', /name.?on.?card|card.?holder|cardholder|cc.?name|holder.?name|name.?on.?the.?card/],
        ['ccExp', /mm\s*\/\s*yy|(exp|expiry|expiration).?date|valid.?(thru|until)/],   // month and year in one box
        ['ccMonth', /(exp|expiry|expiration).*(month|\bmm\b)|(month|\bmm\b).*(exp|expiry)|cc.?month|card.?month/],
        ['ccYear', /(exp|expiry|expiration).*(year|\byy)|(year|\byy).*(exp|expiry)|cc.?year|card.?year/],
        ['ccExp', /expir|exp.?date|\bexp\b|mm\s*\/\s*yy|valid.?(thru|until)/],
        ['email', /e.?mail/],
        ['tel', /phone|mobile|\btel\b|telephone|contact.?number/],
        ['postcode', /post.?code|postal|\bzip/],
        ['line2', /address.?(line)?.?2|addr.?2|apartment|\bapt\b|suite|\bflat\b|\bunit\b|line2/],
        ['line1', /address.?(line)?.?1|addr.?1|street|^address|\baddress\b|house|line1/],
        ['city', /city|town|locality|suburb/],
        ['region', /county|\bstate\b|province|region/],
        ['country', /country/],
        ['org', /company|organi[sz]ation|business/],
        ['given', /first.?name|given.?name|\bfname|forename/],
        ['family', /last.?name|surname|family.?name|\blname/],
        ['name', /full.?name|your.?name|\bname\b/],
      ];
      const kindOf = (el) => {
        if (!el || !['INPUT', 'SELECT', 'TEXTAREA'].includes(el.tagName) || !visible(el)) return null;
        if (el.tagName === 'INPUT' && skip.includes((el.type || '').toLowerCase())) return null;
        const tokens = (el.getAttribute('autocomplete') || '').toLowerCase().split(/\s+/);
        for (const token of tokens) if (byAutocomplete[token]) return byAutocomplete[token];
        if (el.type === 'email') return 'email';
        if (el.type === 'tel' && !/card|cvc|cvv/.test(words(el))) return 'tel';
        const text = words(el);
        if (!text) return null;
        for (const [kind, pattern] of rules) if (pattern.test(text)) return kind;
        return null;
      };
      const isCard = (kind) => kind && kind.startsWith('cc');
      const fieldsAround = (el) => [...(el.form || document).querySelectorAll('input, select, textarea')]
        .map((f) => [f, kindOf(f)]).filter(([, kind]) => kind);

      const setValue = (el, value) => {
        if (value === undefined || value === null || value === '') return;
        if (el.tagName === 'SELECT') {
          const wanted = String(value).toLowerCase();
          const option = [...el.options].find((o) => o.value.toLowerCase() === wanted || o.text.trim().toLowerCase() === wanted);
          if (!option) return false;
          el.value = option.value;
        } else {
          const proto = el.tagName === 'TEXTAREA' ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
          Object.getOwnPropertyDescriptor(proto, 'value').set.call(el, String(value));
        }
        el.dispatchEvent(new Event('input', { bubbles: true }));
        el.dispatchEvent(new Event('change', { bubbles: true }));
        return true;
      };
      // Each field's value from what's being filled (selects get each way a list might spell it).
      const choices = (kind, v, el) => {
        const pad = (n) => String(n).padStart(2, '0');
        switch (kind) {
          case 'ccMonth': return [pad(v.ccMonth), String(v.ccMonth),
            new Date(2000, v.ccMonth - 1, 1).toLocaleString('en', { month: 'long' }),
            new Date(2000, v.ccMonth - 1, 1).toLocaleString('en', { month: 'short' })];
          case 'ccYear': return [String(v.ccYear), String(v.ccYear).slice(2)];
          case 'ccExp': {
            const hint = ((el.placeholder || '') + (el.getAttribute('maxlength') || '')).toLowerCase();
            const long = hint.includes('yyyy') || el.getAttribute('maxlength') === '7';
            return [pad(v.ccMonth) + ' / ' + (long ? v.ccYear : String(v.ccYear).slice(2)), pad(v.ccMonth) + '/' + (long ? v.ccYear : String(v.ccYear).slice(2))];
          }
          case 'street': return [[v.line1, v.line2].filter(Boolean).join('\n')];
          case 'country': return [v.countryCode, v.country];
          case 'region': return [v.region];
          case 'ccCSC': return [];
          default: return [v[kind]];
        }
      };
      window.__dewFillForm = (v) => {
        hide();
        const target = field || document.activeElement || document.body;
        const filling = 'ccNumber' in v ? 'card' : 'address';   // a card fills card fields only, an address the rest
        for (const [el, kind] of fieldsAround(target)) {
          if ((isCard(kind) ? 'card' : 'address') !== filling) continue;
          if (el !== target && el.value && el.tagName !== 'SELECT') continue;   // don't overwrite what's typed
          for (const value of choices(kind, v, el)) {
            if (value === undefined || value === null || value === '' || /undefined|NaN/.test(String(value))) continue;
            if (setValue(el, value) !== false) break;
          }
        }
      };

      // The list under a field: saved cards for card fields, addresses for the rest. A closed shadow root keeps
      // the page's CSS (and scripts) off it.
      let cards = [], addresses = [], host = null, root = null, field = null, items = [], active = -1;
      window.__dewSetFormItems = (c, a) => {
        cards = c || []; addresses = a || [];
        const kind = kindOf(document.activeElement);
        if (kind) show(document.activeElement, kind);
      };
      const hide = () => { if (host) host.style.display = 'none'; items = []; active = -1; };
      const pick = (item, kind) => { hide(); handler.postMessage({ type: 'choose', kind, id: item.id }); };
      const render = (kind) => {
        const list = isCard(kind) ? cards : addresses;
        if (!field || !list.length || kind === 'ccCSC') { hide(); return; }
        if (!host) {
          host = document.createElement('dew-autofill');
          host.style.cssText = 'all:initial;position:fixed;z-index:2147483647;display:none;';
          root = host.attachShadow({ mode: 'closed' });
          document.documentElement.appendChild(host);
        }
        const rect = field.getBoundingClientRect();
        const dark = matchMedia('(prefers-color-scheme: dark)').matches;
        const bg = dark ? '#2c2c2e' : '#ffffff', fg = dark ? '#f2f2f7' : '#1d1d1f';
        const line = dark ? 'rgba(255,255,255,.12)' : 'rgba(0,0,0,.09)', hover = dark ? 'rgba(255,255,255,.08)' : 'rgba(0,0,0,.05)';
        const icon = isCard(kind)
          ? '<svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><rect x="2.5" y="5" width="19" height="14" rx="2.5"/><path d="M2.5 10h19"/></svg>'
          : '<svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><path d="M12 21s-7-6.2-7-11.5A7 7 0 0 1 19 9.5C19 14.8 12 21 12 21z"/><circle cx="12" cy="9.5" r="2.5"/></svg>';
        root.innerHTML = `<style>
          .card { font: 13px -apple-system, system-ui, sans-serif; color: ${fg}; width: ${Math.min(Math.max(rect.width, 280), 420)}px;
                  background: ${bg}; border: 0.5px solid ${line}; border-radius: 12px; padding: 6px; box-sizing: border-box;
                  box-shadow: 0 10px 32px rgba(0,0,0,.2), 0 1px 3px rgba(0,0,0,.08); }
          .item { display: flex; gap: 12px; padding: 8px 10px; border-radius: 8px; align-items: flex-start; }
          .item.on, .item:hover { background: ${hover}; }
          .icon { width: 16px; padding-top: 1px; opacity: .8; flex: none; display: flex; }
          .text { min-width: 0; flex: 1; }
          .title { font-weight: 600; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
          .detail { opacity: .6; font-size: 12px; margin-top: 2px; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
          .sep { height: 1px; background: ${line}; margin: 5px 4px; }
          .manage { padding: 8px 10px 8px 38px; border-radius: 8px; }
          .manage:hover { background: ${hover}; }
        </style><div class="card"><div class="list"></div><div class="sep"></div><div class="manage">Manage Cards &amp; Addresses…</div></div>`;
        const listEl = root.querySelector('.list');
        items = list.map((item, index) => {
          const row = document.createElement('div');
          row.className = 'item' + (index === active ? ' on' : '');
          row.innerHTML = `<div class="icon">${icon}</div><div class="text"><div class="title"></div><div class="detail"></div></div>`;
          row.querySelector('.title').textContent = item.title;
          row.querySelector('.detail').textContent = item.detail || '';
          row.addEventListener('mousedown', (e) => { e.preventDefault(); pick(item, isCard(kind) ? 'card' : 'address'); });
          listEl.appendChild(row);
          return { row, item };
        });
        root.querySelector('.manage').addEventListener('mousedown', (e) => { e.preventDefault(); hide(); handler.postMessage({ type: 'manage' }); });
        host.style.display = 'block';
        const card = root.querySelector('.card'), height = card.offsetHeight, width = card.offsetWidth;
        const below = rect.bottom + 6 + height <= innerHeight;
        host.style.top = (below ? rect.bottom + 6 : Math.max(4, rect.top - height - 6)) + 'px';
        host.style.left = Math.max(4, Math.min(rect.left, innerWidth - width - 4)) + 'px';
      };
      let shownKind = null;
      const show = (el, kind) => { field = el; shownKind = kind; active = -1; render(kind); };
      document.addEventListener('focusin', (e) => {
        const kind = kindOf(e.target);
        if (kind && !(e.target.value && e.target.tagName !== 'SELECT')) show(e.target, kind); else hide();
      }, true);
      document.addEventListener('focusout', () => setTimeout(() => { if (!kindOf(document.activeElement)) hide(); }, 120), true);
      document.addEventListener('input', (e) => { if (e.target === field && e.target.value) hide(); }, true);
      document.addEventListener('keydown', (e) => {
        if (!host || host.style.display === 'none' || !items.length) return;
        if (e.key === 'ArrowDown' || e.key === 'ArrowUp') {
          active = (active + (e.key === 'ArrowDown' ? 1 : -1) + items.length) % items.length;
          items.forEach((item, i) => item.row.classList.toggle('on', i === active));
          e.preventDefault();
        } else if (e.key === 'Enter' && active >= 0) {
          pick(items[active].item, isCard(shownKind) ? 'card' : 'address');
          e.preventDefault(); e.stopPropagation();
        } else if (e.key === 'Escape') { hide(); }
      }, true);
      addEventListener('scroll', () => { if (host && host.style.display !== 'none') render(shownKind); }, { passive: true, capture: true });

      // Ask what's saved once a form with card or address fields appears.
      let asked = false, timer = null;
      const check = () => {
        if (asked) return;
        const found = [...document.querySelectorAll('input, select, textarea')].map(kindOf).filter(Boolean);
        const hasCard = found.some(isCard);
        const addressBits = found.filter((k) => ['line1', 'street', 'postcode', 'city'].includes(k)).length;
        if (hasCard || addressBits >= 2) { asked = true; handler.postMessage({ type: 'request' }); }
      };
      check();
      new MutationObserver(() => { clearTimeout(timer); timer = setTimeout(check, 300); })
        .observe(document.documentElement, { childList: true, subtree: true });

      // A form sent: what was in it, to offer saving (the security code is never sent).
      let lastSent = '';
      const capture = (from) => {
        const values = {};
        for (const [el, kind] of fieldsAround(from)) {
          if (kind === 'ccCSC' || !el.value) continue;
          const text = el.tagName === 'SELECT' ? (el.selectedOptions[0] || {}).text || el.value : el.value;
          if (!values[kind]) values[kind] = text;
        }
        const card = values.ccNumber ? { number: values.ccNumber, name: values.ccName || '', exp: values.ccExp || '',
                                          month: values.ccMonth || '', year: values.ccYear || '' } : null;
        const address = (values.line1 || values.street)
          ? Object.fromEntries(Object.entries(values).filter(([kind]) => !isCard(kind))) : null;
        if (!card && !address) return;
        const key = JSON.stringify([card, address]);
        if (key === lastSent) return;
        lastSent = key;
        handler.postMessage({ type: 'submit', card, address });
      };
      document.addEventListener('submit', (e) => capture(e.target), true);
      document.addEventListener('click', (e) => {
        const button = e.target.closest && e.target.closest('button, input[type=submit], [role=button]');
        if (button) capture(button);
      }, true);
    })();
    """#
}
