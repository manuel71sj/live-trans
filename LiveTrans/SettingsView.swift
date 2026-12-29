#if os(macOS)
import AppKit
#endif
import Security
import SwiftUI

/// @AppStorage 키. 설정 창과 본 창이 같은 값을 읽는다.
enum SettingsKey {
    static let theme = "theme"
    /// 빈 문자열은 시스템 기본 글꼴
    static let fontFamily = "fontFamily"
    /// 원문 본문 크기. 번역은 이보다 2pt 크다.
    static let fontSize = "fontSize"
    /// 빈 문자열은 시스템 기본 입력 장치
    static let inputDeviceUID = "inputDeviceUID"
    /// 전사 원문을 AI로 보정하고 그 보정본으로 번역할지
    static let correctEnabled = "correctEnabled"
}

/// 언어 모델 설정 한 벌의 저장 키. 후보정과 전사 보정이 한 벌씩 따로 갖는다.
/// 제공자는 RefineProvider.rawValue, 모델·effort는 제공자마다 따로 저장한다. effort 빈 문자열은 보내지 않음.
struct LLMSettingsKeys: Sendable {
    let provider: String
    let openAIModel: String
    let openAIEffort: String
    let claudeModel: String
    let claudeEffort: String
    /// 로컬 LLM의 Base URL. `/v1`까지 적는다.
    let localBaseURL: String
    let localModel: String
    let localEffort: String

    static let refine = LLMSettingsKeys(
        provider: "refineProvider",
        openAIModel: "openAIModel", openAIEffort: "openAIEffort",
        claudeModel: "claudeModel", claudeEffort: "claudeEffort",
        localBaseURL: "localBaseURL", localModel: "localModel", localEffort: "localEffort"
    )
    static let correct = LLMSettingsKeys(
        provider: "correctProvider",
        openAIModel: "correctOpenAIModel", openAIEffort: "correctOpenAIEffort",
        claudeModel: "correctClaudeModel", claudeEffort: "correctClaudeEffort",
        localBaseURL: "correctLocalBaseURL", localModel: "correctLocalModel", localEffort: "correctLocalEffort"
    )
    static let meeting = LLMSettingsKeys(
        provider: "meetingModelProvider",
        openAIModel: "meetingOpenAIModel", openAIEffort: "meetingOpenAIEffort",
        claudeModel: "meetingClaudeModel", claudeEffort: "meetingClaudeEffort",
        localBaseURL: "meetingLocalBaseURL", localModel: "meetingLocalModel", localEffort: "meetingLocalEffort"
    )
}

enum RefineProvider: String, CaseIterable {
    case onDevice, openAI, claude, local

    var label: String {
        switch self {
        case .onDevice: "온디바이스"
        case .openAI: "OpenAI API"
        case .claude: "Claude API"
        case .local: "로컬 LLM (OpenAI 호환)"
        }
    }
}

/// 언어 모델 호출 한 번에 쓰는 설정(후보정·전사 보정 공통). API 키는 담지 않고 호출할 때 키체인에서 읽는다.
struct RefineSettings: Sendable {
    let provider: RefineProvider
    let model: String
    let effort: String
    let baseURL: String

    static func current(_ keys: LLMSettingsKeys = .refine) -> RefineSettings {
        let defaults = UserDefaults.standard
        func string(_ key: String) -> String { defaults.string(forKey: key) ?? "" }
        let provider = RefineProvider(rawValue: string(keys.provider)) ?? .onDevice
        switch provider {
        case .onDevice:
            return RefineSettings(provider: provider, model: "", effort: "", baseURL: "")
        case .openAI:
            return RefineSettings(provider: provider, model: string(keys.openAIModel), effort: string(keys.openAIEffort), baseURL: "")
        case .claude:
            return RefineSettings(provider: provider, model: string(keys.claudeModel), effort: string(keys.claudeEffort), baseURL: "")
        case .local:
            return RefineSettings(provider: provider, model: string(keys.localModel), effort: string(keys.localEffort), baseURL: string(keys.localBaseURL))
        }
    }
}

extension Notification.Name {
    /// 같은 키체인 계정을 보이는 다른 설정 구획이 키를 다시 읽는다.
    static let apiKeyChanged = Notification.Name("apiKeyChanged")
}

/// API 키는 로그인 키체인에 둔다. 로컬 서버는 Base URL마다 분리하고 기존 공용 키는 재사용하지 않는다.
private let keychainService = "kr.manuel71.LiveTrans"

nonisolated func localServerURL(_ baseURL: String) -> URL? {
    guard var components = URLComponents(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines)),
          let scheme = components.scheme?.lowercased(), scheme == "https" || scheme == "http",
          let host = components.host?.lowercased(), !host.isEmpty,
          components.user == nil, components.password == nil, components.query == nil, components.fragment == nil
    else { return nil }
    components.scheme = scheme
    components.host = host
    return components.url
}

private nonisolated func apiKeyAccount(for provider: RefineProvider, baseURL: String) -> String? {
    switch provider {
    case .onDevice: nil
    case .local: localServerURL(baseURL).map { "local:\($0.absoluteString)" }
    case .openAI, .claude: provider.rawValue
    }
}

private nonisolated func keychainQuery(_ account: String) -> [String: Any] {
    [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: keychainService,
        kSecAttrAccount as String: account,
    ]
}

nonisolated func readAPIKey(for provider: RefineProvider, baseURL: String) -> String {
    guard let account = apiKeyAccount(for: provider, baseURL: baseURL) else { return "" }
    var query = keychainQuery(account)
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    var item: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return "" }
    return String(decoding: data, as: UTF8.self)
}

/// 갱신하고, 항목이 없을 때만 추가한다. 지운 뒤 추가하면 추가가 실패할 때 기존 키를 잃는다.
private nonisolated func writeAPIKey(_ key: String, account: String) -> OSStatus {
    let data = Data(key.utf8)
    let query = keychainQuery(account)
    let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
    if status == errSecItemNotFound {
        var attributes = query
        attributes[kSecValueData as String] = data
        return SecItemAdd(attributes as CFDictionary, nil)
    }
    return status
}

/// 제공자의 모델 목록 API(GET <base>/models)에서 모델 id를 받아 온다.
nonisolated func fetchModelIDs(provider: RefineProvider, baseURL: String) async throws -> [String] {
    let base: URL?
    switch provider {
    case .onDevice: return []
    case .openAI: base = URL(string: "https://api.openai.com/v1")
    case .claude: base = URL(string: "https://api.anthropic.com/v1")
    case .local: base = localServerURL(baseURL)
    }
    guard var url = base?.appending(path: "models") else { throw URLError(.badURL) }
    let apiKey = readAPIKey(for: provider, baseURL: baseURL)
    // Claude는 한 번에 20개만 주므로 최대치로 받는다.
    if provider == .claude { url.append(queryItems: [URLQueryItem(name: "limit", value: "1000")]) }
    var request = URLRequest(url: url)
    if provider == .claude {
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
    } else if !apiKey.isEmpty {
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
    }
    struct ModelList: Decodable {
        struct Model: Decodable { let id: String }
        let data: [Model]
    }
    let (data, _) = try await URLSession.shared.data(for: request)
    return try JSONDecoder().decode(ModelList.self, from: data).data.map(\.id).sorted()
}

enum Theme: String, CaseIterable {
    case system, light, dark

    var label: String {
        switch self {
        case .system: "시스템 설정"
        case .light: "라이트"
        case .dark: "다크"
        }
    }

    #if os(macOS)
    /// nil이면 시스템 외관을 따른다.
    var appearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
    #else
    var appearance: UIUserInterfaceStyle {
        switch self {
        case .system: .unspecified
        case .light: .light
        case .dark: .dark
        }
    }
    #endif
}

struct SettingsView: View {
    @AppStorage(SettingsKey.theme) private var theme = Theme.system
    @AppStorage(SettingsKey.fontFamily) private var fontFamily = ""
    @AppStorage(SettingsKey.fontSize) private var fontSize = 15.0
    #if os(macOS)
    @AppStorage(SettingsKey.inputDeviceUID) private var inputDeviceUID = ""
    #endif
    @AppStorage(SettingsKey.correctEnabled) private var correctEnabled = false
    @AppStorage(Glossary.storageKey) private var glossaryData = Data()
    @State private var showsGlossary = false
    @State private var fontFamilies: [String] = []
    #if os(macOS)
    @State private var inputDevices: [AudioInputDevice] = []
    #endif

    var body: some View {
        Form {
            Section {
                Picker("테마", selection: $theme) {
                    ForEach(Theme.allCases, id: \.self) { theme in
                        Text(theme.label).tag(theme)
                    }
                }
                Picker("본문 글꼴", selection: $fontFamily) {
                    Text("시스템 기본").tag("")
                    Divider()
                    ForEach(fontFamilies, id: \.self) { family in
                        Text(family).tag(family)
                    }
                }
                LabeledContent("글자 크기") {
                    Text("원문 \(Int(fontSize))pt · 번역 \(Int(fontSize) + 2)pt")
                        .monospacedDigit()
                        .foregroundStyle(Palette.mutedForeground)
                    Stepper("글자 크기", value: $fontSize, in: 11...32, step: 1)
                        .labelsHidden()
                }
            } header: {
                editorialSectionHeader("화면")
            }
            #if os(macOS)
            Section {
                Picker("입력 장치", selection: $inputDeviceUID) {
                    Text("시스템 기본").tag("")
                    Divider()
                    ForEach(inputDevices, id: \.uid) { device in
                        Text(device.name).tag(device.uid)
                    }
                }
            } header: {
                editorialSectionHeader("오디오")
            }
            #endif
            Section {
                Toggle("AI로 전사 보정", isOn: $correctEnabled)
                if correctEnabled {
                    LLMSettingsFields(keys: .correct)
                }
            } header: {
                editorialSectionHeader("전사 보정")
            }
            Section {
                LLMSettingsFields(keys: .refine)
            } header: {
                editorialSectionHeader("후보정")
            }
            Section {
                Button("용어집 편집…") { showsGlossary = true }
            } header: {
                editorialSectionHeader("용어집")
            }
            Section {
                LLMSettingsFields(keys: .meeting)
                Text("전사 보정·후보정의 제공자와 별도로 설정합니다. 외부 모델은 요청할 때마다 전송 범위를 확인합니다.")
                    .foregroundStyle(Palette.mutedForeground)
            } header: {
                editorialSectionHeader("회의 작업용 모델")
            }
        }
        .formStyle(.grouped)
        .editorialSheetChrome()
        .sheet(isPresented: $showsGlossary) {
            GlossaryEditor(entries: Glossary.entries(from: glossaryData)) { data in
                glossaryData = data
            }
        }
        #if os(macOS)
        .frame(width: 460)
        // 설정 창 높이를 내용에 맞춘다. 지정하지 않으면 Form이 늘어나 아래가 빈다.
        .fixedSize(horizontal: false, vertical: true)
        #endif
        .task {
            #if os(macOS)
            fontFamilies = NSFontManager.shared.availableFontFamilies.sorted()
            inputDevices = AudioInputDevices.all()
            #else
            fontFamilies = UIFont.familyNames.sorted()
            #endif
        }
    }
}

private struct GlossaryEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var entries: [GlossaryEntry]
    let save: (Data) -> Void

    var body: some View {
        let cleaned = entries.map(\.trimmed)
        NavigationStack {
            Form {
                Section {
                    Text("현재 문단과 일치한 용어만 기존 보정에 사용합니다. 외부 제공자가 설정되어 있으면 관련 표기가 그 서버로 전송될 수 있습니다.")
                        .foregroundStyle(Palette.mutedForeground)
                    Button("용어 추가", systemImage: "plus") { entries.append(GlossaryEntry()) }
                }
                ForEach($entries) { $entry in
                    Section {
                        TextField("인식되는 원문 표기", text: $entry.source)
                        TextField("전사 교정 표기 (선택)", text: $entry.correction)
                        TextField("선호 번역 (선택)", text: $entry.translation)
                        Button("이 용어 삭제", systemImage: "trash", role: .destructive) {
                            entries.removeAll { $0.id == entry.id }
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .editorialSheetChrome()
            .navigationTitle("용어집")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("취소") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("저장") {
                        guard let data = try? JSONEncoder().encode(cleaned) else { return }
                        save(data)
                        dismiss()
                    }
                    .disabled(!cleaned.allSatisfy(\.isValid))
                }
            }
        }
        #if os(macOS)
        .frame(width: 460, height: 430)
        #endif
    }
}

/// 언어 모델 설정 한 벌의 입력 칸(제공자·Base URL·모델·Effort·API 키). 후보정과 전사 보정 구획이 함께 쓴다.
private struct LLMSettingsFields: View {
    @AppStorage private var provider: RefineProvider
    @AppStorage private var openAIModel: String
    @AppStorage private var openAIEffort: String
    @AppStorage private var claudeModel: String
    @AppStorage private var claudeEffort: String
    @AppStorage private var localBaseURL: String
    @AppStorage private var localModel: String
    @AppStorage private var localEffort: String
    @State private var apiKey = ""
    @State private var loadedAccount: String?
    @State private var keySaveError: String?
    /// 고른 제공자의 API에서 받아 온 모델 id. 비어 있으면 모델을 직접 입력한다.
    @State private var models: [String] = []

    init(keys: LLMSettingsKeys) {
        _provider = AppStorage(wrappedValue: .onDevice, keys.provider)
        _openAIModel = AppStorage(wrappedValue: "", keys.openAIModel)
        _openAIEffort = AppStorage(wrappedValue: "", keys.openAIEffort)
        _claudeModel = AppStorage(wrappedValue: "", keys.claudeModel)
        _claudeEffort = AppStorage(wrappedValue: "", keys.claudeEffort)
        _localBaseURL = AppStorage(wrappedValue: "", keys.localBaseURL)
        _localModel = AppStorage(wrappedValue: "", keys.localModel)
        _localEffort = AppStorage(wrappedValue: "", keys.localEffort)
    }

    /// 고른 제공자의 모델·effort 저장 값
    private var model: Binding<String> {
        switch provider {
        case .onDevice: .constant("")
        case .openAI: $openAIModel
        case .claude: $claudeModel
        case .local: $localModel
        }
    }

    private var effort: Binding<String> {
        switch provider {
        case .onDevice: .constant("")
        case .openAI: $openAIEffort
        case .claude: $claudeEffort
        case .local: $localEffort
        }
    }

    private var account: String? { apiKeyAccount(for: provider, baseURL: localBaseURL) }

    private var keyEntry: Binding<String> {
        let scope = account
        return Binding {
            loadedAccount == scope ? apiKey : ""
        } set: { value in
            guard let scope, account == scope else { return }
            loadedAccount = scope
            apiKey = value
            let result = writeAPIKey(value, account: scope)
            guard result == errSecSuccess else {
                keySaveError = "API 키를 키체인에 저장하지 못했습니다. (\(result))"
                return
            }
            keySaveError = nil
            NotificationCenter.default.post(name: .apiKeyChanged, object: scope)
        }
    }

    var body: some View {
        Group {
            Picker("제공자", selection: $provider) {
                ForEach(RefineProvider.allCases, id: \.self) { provider in
                    Text(provider.label).tag(provider)
                }
            }
            if provider != .onDevice {
                if provider == .local {
                    TextField("Base URL", text: $localBaseURL, prompt: Text("http://192.168.0.10:8000/v1"))
                        #if os(iOS)
                        // iOS 키보드가 첫 글자를 대문자로 바꾸고 자동 수정해 주소가 달라지지 않게 한다.
                        .keyboardType(.URL)
                        .textContentType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        #endif
                }
                if models.isEmpty {
                    TextField("모델", text: model)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        #endif
                } else {
                    Picker("모델", selection: model) {
                        // 저장된 값이 목록에 없으면 그 값도 보여 고른 것이 바뀌지 않게 한다.
                        if !models.contains(model.wrappedValue) {
                            Text(model.wrappedValue.isEmpty ? "선택 안 함" : model.wrappedValue).tag(model.wrappedValue)
                        }
                        ForEach(models, id: \.self) { id in
                            Text(id).tag(id)
                        }
                    }
                }
                Picker("Effort", selection: effort) {
                    Text("지정 안 함").tag("")
                    Text("low").tag("low")
                    Text("medium").tag("medium")
                    Text("high").tag("high")
                }
                SecureField(provider == .local ? "API 키 (선택)" : "API 키", text: keyEntry)
                    .disabled(account == nil)
                if let keySaveError { Text(keySaveError).foregroundStyle(Palette.onAir) }
                if provider == .local {
                    Text("키는 입력한 Base URL에만 적용됩니다. 이전 공용 로컬 키는 다시 입력하세요.")
                        .foregroundStyle(Palette.mutedForeground)
                }
            }
        }
        .task(id: account) {
            loadedAccount = account
            keySaveError = nil
            apiKey = readAPIKey(for: provider, baseURL: localBaseURL)
        }
        // 입력 도중 기다린 뒤, 실제 조회 주소에 연결된 키만 키체인에서 읽는다.
        .task(id: [provider.rawValue, localBaseURL, apiKey]) {
            models = []
            guard account != nil else { return }
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            let results = try? await fetchModelIDs(provider: provider, baseURL: localBaseURL)
            guard !Task.isCancelled else { return }
            models = results ?? []
        }
        .onReceive(NotificationCenter.default.publisher(for: .apiKeyChanged)) { notification in
            if let changed = notification.object as? String, changed == account {
                loadedAccount = changed
                keySaveError = nil
                apiKey = readAPIKey(for: provider, baseURL: localBaseURL)
            }
        }
    }
}
