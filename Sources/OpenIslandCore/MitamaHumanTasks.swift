import Foundation

/// 島に題・本文を出してよい区分の許可リスト。mos_human_tasks.domain の実データのうち個人側の4つ（決める・承認の大半は mitama）。
/// business・未知・区分なしは出さない。増やす時は根拠の実データを確かめてから。
public enum IslandDomainPolicy {
    static let contentAllowed: Set<String> = ["personal", "mitama", "gig", "shop"]

    /// 題・本文・続きの作業・推奨・選択肢・出どころに含まれたら、区分に関わらず会社扱い。
    /// DB の `mos_is_company_content` と同じ語＋具現。区分は書き手の申告なので、広めに伏せる側へ倒す。
    private static let companyMarkers = [
        "gugen", "グゲン", "具現", "マカセタ", "makaseta", "株式会社", "御社", "請求", "見積", "契約", "発注", "取引", "商談", "顧客", "会社",
    ]

    public static func mayShowContent(domain: String?) -> Bool {
        guard let domain else { return false }
        return contentAllowed.contains(domain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    static func normalizedForCompanyScan(_ text: String) -> String {
        // 空白・記号・見えない文字を挟んだ書き方と、ひらがな書きも同じ語として扱う。
        let folded = text.precomposedStringWithCompatibilityMapping.lowercased()
        let katakana = folded.applyingTransform(.hiraganaToKatakana, reverse: false) ?? folded
        // `CharacterSet.alphanumerics` は結合記号も含むので使わない（異体字セレクタなどを挟むと語が一致しなくなる）。
        return String(String.UnicodeScalarView(katakana.unicodeScalars.filter {
            guard !$0.properties.isDefaultIgnorableCodePoint else { return false }
            switch $0.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
                 .decimalNumber, .letterNumber, .otherNumber: return true
            default: return false
            }
        }))
    }

    public static func mentionsCompany(_ texts: String?...) -> Bool {
        let haystack = texts.compactMap { $0 }.map(normalizedForCompanyScan)
        return companyMarkers.contains { marker in haystack.contains { $0.contains(marker) } }
    }
}

public struct MitamaHumanTask: Decodable, Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let body: String?
    public let resumeObjective: String?
    public let createdAt: Date
    /// 依頼の出どころ（grok-relay / dots-relay / codex-relay / approval-relay など）。欠けた行は mitama 扱い。
    public var source: String? = nil
    /// relay(Mac の Paseo) / dots-dispatch(アリス。振り分け役が拾うので島はジョブを積まない)
    public var resumeAgent: String? = nil
    /// business / personal など。business は島に中身を出さない。
    public var domain: String? = nil
    /// 推奨と選択肢は画面に出さず、会社の件かどうかの判定にだけ使う。
    var recommended: String? = nil
    var options: JSONText? = nil

    /// 形を決めずに、JSON の中の文字列だけを集める（選択肢の形が変わっても依頼の読み取りを落とさない）。
    struct JSONText: Decodable, Equatable, Sendable {
        let text: String

        init(from decoder: Decoder) throws {
            if let list = try? decoder.singleValueContainer().decode([JSONText].self) {
                text = list.map(\.text).joined(separator: "\n")
            } else if let object = try? decoder.singleValueContainer().decode([String: JSONText].self) {
                text = object.values.map(\.text).joined(separator: "\n")
            } else {
                text = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
            }
        }
    }

    public var originLabel: String {
        guard let source else { return "mitama" }
        // 会社の件は、一覧に無い出どころの生の名前も出さない（名前自体に会社の語が入りうる）。
        return Self.senderNames[source] ?? (isCompany ? "mitama" : source)
    }

    /// 承認（権限待ち）か、判断（決める）か。島の印と文言を分ける。
    public var islandKind: IslandKind {
        source == "approval-relay" ? .approval : .decision
    }

    public enum IslandKind: Equatable, Sendable {
        case decision
        case approval
    }

    /// 島に出す見出し。会社の件は中身をアプリで見てもらい、島には件名も出さない。
    public var islandHeadline: String {
        isCompany ? Self.companyPlaceholder : title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 島に出す一行。会社の件・空の本文は出さない。
    public var islandDetail: String? {
        guard !isCompany, let body else { return nil }
        let firstLine = body.split(whereSeparator: \.isNewline).first.map { $0.trimmingCharacters(in: .whitespaces) }
        guard let firstLine, !firstLine.isEmpty else { return nil }
        return firstLine
    }

    /// 題・本文を島に出してよい区分だけを許可する。会社・nil・未知の区分は閉じる側（会社と同じ扱い）。
    public var isCompany: Bool {
        guard IslandDomainPolicy.mayShowContent(domain: domain) else { return true }
        return IslandDomainPolicy.mentionsCompany(title, body, resumeObjective, recommended, source, options?.text)
    }

    /// 画面が使う本文の読み口。会社・不明は定型文だけ。
    public var islandBody: String {
        isCompany ? Self.companyBodyNotice : (body ?? "（本文なし）")
    }

    /// 画面が使う実行内容の読み口。会社・不明・振り分け役の件・空は nil。
    public var islandObjective: String? {
        guard !isCompany, resumeAgent != "dots-dispatch",
              let objective = resumeObjective?.trimmingCharacters(in: .whitespacesAndNewlines),
              !objective.isEmpty else { return nil }
        return resumeObjective
    }

    static let companyPlaceholder = "会社の件（中身はアプリで）"
    static let companyBodyNotice = "会社の件です。中身は Hub で確認してください。"

    static let senderNames: [String: String] = [
        "grok-relay": "Grok",
        "dots-relay": "Dots",
        "claude-relay": "Claude",
        "codex-relay": "Codex",
        "gemini-relay": "Gemini",
        "opencode-relay": "OpenCode",
        "cursor-relay": "Cursor",
        "approval-relay": "Paseo",
    ]

    enum CodingKeys: String, CodingKey {
        case id, title, body, source, domain, recommended, options
        case resumeObjective = "resume_objective"
        case resumeAgent = "resume_agent"
        case createdAt = "created_at"
    }
}

/// Reads what is waiting. The island has a service key and no owner login, so it never answers a decision (v305): the owner
/// answers through `mos_human_answer` in the Hub, or in the signed-in Mac app.
public struct MitamaHumanTaskClient: Sendable {
    public enum ClientError: Error, LocalizedError {
        case invalidRequest, requestFailed(Int)
        public var errorDescription: String? {
            switch self {
            case .invalidRequest: "依頼の形式が正しくありません"
            case .requestFailed(let status): "判断待ちの通信に失敗しました (HTTP \(status))"
            }
        }
    }
    private let environment: MitamaEnvironment
    private let transport: @Sendable (URLRequest) async throws -> (Data, URLResponse)

    public init(environment: MitamaEnvironment, session: URLSession = .shared) {
        self.environment = environment
        transport = { try await session.data(for: $0) }
    }

    public init(environment: MitamaEnvironment, transport: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse)) {
        self.environment = environment
        self.transport = transport
    }

    /// 開いている判断・承認のすべて。出どころは絞らない（絞ると他の AI の依頼が島から消える）。
    public static func openTasksURL(environment: MitamaEnvironment) -> URL? {
        environment.endpoint("mos_human_tasks", queryItems: [
            .init(name: "status", value: "eq.open"),
            .init(name: "select", value: "id,title,body,resume_objective,created_at,source,resume_agent,domain,recommended,options"),
            .init(name: "order", value: "created_at.asc"),
        ])
    }

    public func fetchOpen() async throws -> [MitamaHumanTask] {
        guard let url = Self.openTasksURL(environment: environment) else { throw ClientError.invalidRequest }
        let data = try await send(url: url)
        return try MitamaNotificationClient(environment: environment)
            .decoder.decode([MitamaHumanTask].self, from: data)
    }

    private func send(url: URL) async throws -> Data {
        var request = environment.authorized(URLRequest(url: url))
        request.httpMethod = "GET"
        request.timeoutInterval = 30
        let (data, response) = try await transport(request)
        guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode) else {
            throw ClientError.requestFailed((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
        return data
    }
}
