import SwiftUI

/// Settings › Cards & Addresses: what checkout and delivery forms can be filled with. Opening a saved card shows its
/// number, so it asks for Touch ID / Face ID first.
struct AutofillSettingsView: View {
    @Environment(BrowserStore.self) private var store
    @State private var editingCard: SavedCard?
    @State private var editingAddress: SavedAddress?
    @State private var problem: String?

    var body: some View {
        let autofill = store.autofill
        Form {
            Section {
                ForEach(autofill.sortedCards) { card in
                    Button { open(card) } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "creditcard").foregroundStyle(.secondary).frame(width: 22)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(card.title)
                                Text([card.name, card.expiry.isEmpty ? "" : "Expires \(card.expiry)"].filter { !$0.isEmpty }.joined(separator: " · "))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .contextMenu { Button("Delete", systemImage: "trash", role: .destructive) { autofill.delete(card) } }
                }
                .onDelete { offsets in offsets.map { autofill.sortedCards[$0] }.forEach(autofill.delete) }
                Button("Add Card…", systemImage: "plus") { editingCard = SavedCard() }
            } header: {
                Text("Cards")
            } footer: {
                Text("The security code (CVC) is never saved. Filling in a card asks for Touch ID or Face ID first.")
            }

            Section {
                ForEach(autofill.sortedAddresses) { address in
                    Button { editingAddress = address } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "mappin.and.ellipse").foregroundStyle(.secondary).frame(width: 22)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(address.title.isEmpty ? "Address" : address.title)
                                if !address.detail.isEmpty { Text(address.detail).font(.caption).foregroundStyle(.secondary) }
                            }
                            Spacer()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .contextMenu { Button("Delete", systemImage: "trash", role: .destructive) { autofill.delete(address) } }
                }
                .onDelete { offsets in offsets.map { autofill.sortedAddresses[$0] }.forEach(autofill.delete) }
                Button("Add Address…", systemImage: "plus") { editingAddress = SavedAddress() }
            } header: {
                Text("Addresses")
            } footer: {
                Text("Kept on this device only, encrypted. Dew offers to save a card or address when you send a form with a new one (never in private browsing).")
            }

            if autofill.isLocked {
                Text("Your saved cards and addresses couldn't be opened (the Keychain didn't allow it), so nothing new is saved until they can be.")
                    .font(.footnote).foregroundStyle(.orange)
            }
        }
        .formStyle(.grouped)
        .sheet(item: $editingCard) { card in
            CardEditor(card: card, isNew: !autofill.cards.contains { $0.id == card.id }).environment(store)
        }
        .sheet(item: $editingAddress) { address in
            PostalAddressEditor(address: address, isNew: !autofill.addresses.contains { $0.id == address.id }).environment(store)
        }
        .alert("Couldn't confirm it's you", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(problem ?? "") }
    }

    /// A saved card shows its full number, so you confirm it's you first.
    private func open(_ card: SavedCard) {
        Task {
            if await AutofillStore.confirmOwner("show your saved card") { editingCard = card }
            else { problem = "Your card stays hidden until Touch ID, Face ID or your passcode confirms it's you." }
        }
    }
}

/// Adding or changing a card.
private struct CardEditor: View {
    @Environment(BrowserStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State var card: SavedCard
    let isNew: Bool

    var body: some View {
        let digits = card.number.filter(\.isNumber)
        let valid = SavedCard.isValid(digits)
        let thisYear = Calendar.current.component(.year, from: .now)
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("Card number", text: $card.number)
                        #if os(iOS)
                        .keyboardType(.numberPad)
                        #endif
                        .textContentType(.creditCardNumber)
                    TextField("Name on card", text: $card.name)
                        .textContentType(.creditCardName)
                    Picker("Expiry month", selection: $card.expMonth) {
                        Text("–").tag(0)
                        ForEach(1...12, id: \.self) { Text(String(format: "%02d", $0)).tag($0) }
                    }
                    Picker("Expiry year", selection: $card.expYear) {
                        Text("–").tag(0)
                        ForEach(Array(Set((thisYear...(thisYear + 15)).map { $0 } + (card.expYear > 0 ? [card.expYear] : []))).sorted(), id: \.self) {
                            Text(String($0)).tag($0)
                        }
                    }
                    TextField("Nickname (optional)", text: $card.nickname)
                } footer: {
                    if !digits.isEmpty && !valid { Text("That isn't a valid card number.").foregroundStyle(.orange) }
                    else if valid { Text(SavedCard.brand(of: digits)) }
                }
            }
            .formStyle(.grouped)
            HStack {
                if !isNew {
                    Button("Delete", role: .destructive) { store.autofill.delete(card); dismiss() }
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(isNew ? "Add" : "Save") {
                    card.number = digits
                    store.autofill.save(card)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(!valid)
            }
            .padding()
        }
        #if os(macOS)
        .frame(width: 440, height: 380)
        #endif
    }
}

/// Adding or changing an address.
private struct PostalAddressEditor: View {
    @Environment(BrowserStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State var address: SavedAddress
    let isNew: Bool

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("Full name", text: $address.name).textContentType(.name)
                    TextField("Company (optional)", text: $address.organization).textContentType(.organizationName)
                }
                Section {
                    TextField("Address line 1", text: $address.line1).textContentType(.streetAddressLine1)
                    TextField("Address line 2", text: $address.line2).textContentType(.streetAddressLine2)
                    TextField("Town or city", text: $address.city).textContentType(.addressCity)
                    TextField("County", text: $address.region).textContentType(.addressState)
                    TextField("Postcode", text: $address.postcode).textContentType(.postalCode)
                        #if os(iOS)
                        .textInputAutocapitalization(.characters)
                        #endif
                    TextField("Country", text: $address.country).textContentType(.countryName)
                }
                Section {
                    TextField("Email", text: $address.email).textContentType(.emailAddress)
                        #if os(iOS)
                        .keyboardType(.emailAddress).textInputAutocapitalization(.never)
                        #endif
                    TextField("Phone", text: $address.phone).textContentType(.telephoneNumber)
                        #if os(iOS)
                        .keyboardType(.phonePad)
                        #endif
                }
            }
            .formStyle(.grouped)
            HStack {
                if !isNew {
                    Button("Delete", role: .destructive) { store.autofill.delete(address); dismiss() }
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(isNew ? "Add" : "Save") {
                    store.autofill.save(address)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(address.line1.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding()
        }
        #if os(macOS)
        .frame(width: 440, height: 560)
        #endif
    }
}
