import SwiftUI
import os

/// View for manually entering a pairing code when QR scanning isn't possible
struct ManualPairingView: View {
    @Binding var isPresented: Bool
    let onPair: (String) -> Void
    @AppStorage("appLanguage") private var appLanguage: String = ""

    @State private var bridgeAddress = ""
    @State private var pairingCode = ""
    @State private var fingerprint = ""
    @State private var useHTTPS = true
    @State private var pairingType: PairingTypeOption = .local

    @State private var showingError = false
    @State private var errorMessage = ""
    @State private var isPairing = false
    
    @FocusState private var focusedField: Field?
    
    enum Field {
        case address, code, fingerprint
    }
    
    enum PairingTypeOption: String, CaseIterable {
        case local = "Local Bridge"
        case tailscale = "Tailscale"

        var path: String {
            switch self {
            case .local: return "/pair/local"
            case .tailscale: return "/pair/tailscale"
            }
        }

        var requiresFingerprint: Bool {
            switch self {
            case .local: return true
            case .tailscale: return false
            }
        }

        static var allCasesWithEnterprise: [PairingTypeOption] {
            let cases = PairingTypeOption.allCases
            // Enterprise transport providers appear after built-in options
            return cases
        }
    }
    
    var body: some View {
        NavigationStack {
            ZStack {
                Form {
                    Section {
                        Picker("Connection Type", selection: $pairingType) {
                            ForEach(PairingTypeOption.allCases, id: \.self) { option in
                                Text(option.rawValue).tag(option)
                            }
                        }
                    } header: {
                        Text("Pairing Type")
                    } footer: {
                        switch pairingType {
                        case .local:
                            Text("For Aptove Router instances running on your local network")
                        case .tailscale:
                            Text("For Aptove Router instances using Tailscale. Your iPhone must be on the same tailnet. Enter the MagicDNS hostname shown in the Aptove Router terminal (e.g. my-laptop.tail1234.ts.net).")
                        }
                    }
                    
                    if pairingType == .local {
                        Section {
                            Toggle("Use HTTPS", isOn: $useHTTPS)
                                .listRowBackground(Color.clear)
                        }
                    }

                    Section {
                        TextField("Aptove Router Address (e.g., 192.168.1.100:8080)", text: $bridgeAddress)
                            .textContentType(.URL)
                            .keyboardType(.URL)
                            .autocapitalization(.none)
                            .autocorrectionDisabled()
                            .focused($focusedField, equals: .address)
                    } header: {
                        Text("Aptove Router Address")
                    } footer: {
                        if pairingType == .tailscale {
                            Text("Enter the MagicDNS hostname shown in the Aptove Router terminal")
                        } else {
                            Text("Enter the IP address and port shown in your terminal")
                        }
                    }
                    
                    Section {
                        TextField("Pairing Code (6 digits)", text: $pairingCode)
                            .keyboardType(.numberPad)
                            .focused($focusedField, equals: .code)
                            .onChange(of: pairingCode) { _, newValue in
                                // Limit to 6 digits
                                let filtered = newValue.filter { $0.isNumber }
                                if filtered.count > 6 {
                                    pairingCode = String(filtered.prefix(6))
                                } else {
                                    pairingCode = filtered
                                }
                            }
                    } header: {
                        Text("Pairing Code")
                    } footer: {
                        Text("Enter the 6-digit code shown in your terminal. Codes expire after 60 seconds.")
                    }
                    
                    if pairingType.requiresFingerprint {
                        Section {
                            TextField("XX:XX:XX:XX...", text: $fingerprint)
                                .font(.system(.body, design: .monospaced))
                                .autocapitalization(.none)
                                .autocorrectionDisabled()
                                .focused($focusedField, equals: .fingerprint)
                                .onChange(of: fingerprint) { _, newValue in
                                    if newValue.hasPrefix("SHA256:") {
                                        fingerprint = String(newValue.dropFirst(7))
                                    }
                                }
                        } header: {
                            Text("Certificate Fingerprint")
                        } footer: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("pairing_fingerprint_hint")
                                Text("pairing_mitm_warning")
                                    .foregroundColor(.orange)
                            }
                        }
                    }
                    
                    Section {
                        Button {
                            startPairing()
                        } label: {
                            HStack {
                                Spacer()
                                Text("Connect")
                                    .fontWeight(.semibold)
                                Spacer()
                            }
                        }
                        .disabled(!isValid || isPairing)
                    }
                }
                .disabled(isPairing)
                
                // Pairing progress overlay
                if isPairing {
                    Color.black.opacity(0.7)
                        .ignoresSafeArea()
                    
                    VStack(spacing: 20) {
                        ProgressView()
                            .progressViewStyle(CircularProgressViewStyle(tint: .white))
                            .scaleEffect(1.5)
                        
                        Text("Connecting to Aptove Router...")
                            .font(.headline)
                            .foregroundColor(.white)
                        
                        if pairingType == .local {
                            Text("Validating certificate fingerprint...")
                                .font(.subheadline)
                                .foregroundColor(.white.opacity(0.8))
                        } else if pairingType == .tailscale {
                            Text("Connecting via Tailscale...")
                                .font(.subheadline)
                                .foregroundColor(.white.opacity(0.8))
                        }
                        
                        Button {
                            isPairing = false
                        } label: {
                            Text("Cancel")
                                .font(.headline)
                                .foregroundColor(.white)
                                .padding(.horizontal, 32)
                                .padding(.vertical, 12)
                                .background(Color.red.opacity(0.8))
                                .cornerRadius(10)
                        }
                        .padding(.top, 8)
                    }
                    .padding(40)
                    .background(.ultraThinMaterial)
                    .cornerRadius(20)
                }
            }
            .navigationTitle(Bundle.localized("Enter Pairing Code", language: appLanguage))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        isPresented = false
                    }
                }
                
            }
            .alert("Pairing Error", isPresented: $showingError) {
                Button("OK") {
                    errorMessage = ""
                }
            } message: {
                Text(errorMessage)
            }
        }
    }
    
    private var isValid: Bool {
        let hasAddress = !bridgeAddress.trimmingCharacters(in: .whitespaces).isEmpty
        let hasCode = pairingCode.count == 6
        
        if pairingType.requiresFingerprint {
            let hasFingerprint = !fingerprint.trimmingCharacters(in: .whitespaces).isEmpty
            return hasAddress && hasCode && hasFingerprint
        }
        
        return hasAddress && hasCode
    }
    
    private func startPairing() {
        isPairing = true
        
        // Build the pairing URL
        let scheme = (pairingType == .local && useHTTPS) || pairingType == .tailscale ? "https" : "http"
        let address = bridgeAddress.trimmingCharacters(in: .whitespaces)
        let code = pairingCode.trimmingCharacters(in: .whitespaces)
        
        var urlString = "\(scheme)://\(address)\(pairingType.path)?code=\(code)"
        
        // Add fingerprint for local connections
        if pairingType == .local && !fingerprint.isEmpty {
            let fp = fingerprint.trimmingCharacters(in: .whitespaces)
            // URL encode the fingerprint (colons become %3A)
            if let encoded = fp.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
                urlString += "&fp=\(encoded)"
            }
        }
        
        Logger.pairing.debug("ManualPairingView: Built pairing URL: \(urlString)")
        
        // Validate URL
        guard URL(string: urlString) != nil else {
            errorMessage = String(localized: "Invalid URL format. Please check the Aptove Router address.")
            showingError = true
            isPairing = false
            return
        }
        
        // Call the pairing handler
        onPair(urlString)
        
        // Note: isPairing will be reset by parent when pairing completes/fails
    }
}

#Preview {
    ManualPairingView(
        isPresented: .constant(true),
        onPair: { url in print("Pairing with: \(url)") }
    )
}
