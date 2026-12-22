import Foundation

enum SpeechEmotion: String, Sendable, Equatable, Codable {
    static let prosodyEnabledKey = "tts.emotionProsodyEnabled"

    static var isProsodyEnabled: Bool {
        UserDefaults.standard.object(forKey: prosodyEnabledKey) as? Bool ?? true
    }

    case neutral
    case happy
    case excited
    case sad
    case angry
    case surprised
    case gentle

    var label: String {
        switch self {
        case .neutral: return "通常"
        case .happy: return "嬉しい"
        case .excited: return "元気"
        case .sad: return "悲しい"
        case .angry: return "怒り"
        case .surprised: return "驚き"
        case .gentle: return "優しい"
        }
    }

    var emoji: String {
        switch self {
        case .neutral: return ""
        case .happy: return "😊"
        case .excited: return "✨"
        case .sad: return "😢"
        case .angry: return "😠"
        case .surprised: return "😮"
        case .gentle: return "☺️"
        }
    }

    /// Pitch multiplier and rate offset for Apple AVSpeechSynthesizer prosody control.
    var appleProsody: (pitch: Float, rateOffset: Float) {
        switch self {
        case .neutral: return (1.00, 0.02)
        case .happy: return (1.12, 0.04)
        case .excited: return (1.18, 0.06)
        case .sad: return (0.88, -0.04)
        case .angry: return (0.93, 0.05)
        case .surprised: return (1.15, 0.05)
        case .gentle: return (1.05, -0.02)
        }
    }

    /// Pitch shift (in cents) and playback rate for neural TTS engines (Kokoro / PocketTTS).
    var neuralProsody: (pitchCents: Float, rate: Float) {
        switch self {
        case .neutral: return (0, 1.00)
        case .happy: return (85, 1.04)
        case .excited: return (125, 1.07)
        case .sad: return (-95, 0.93)
        case .angry: return (-55, 1.05)
        case .surprised: return (110, 1.06)
        case .gentle: return (40, 0.96)
        }
    }
}

struct SpeechPreparedSegment: Sendable, Equatable {
    let spokenText: String
    let emotion: SpeechEmotion
}

/// Cleans LLM output, detects emotion cues (kaomoji / emoji / stage directions),
/// and converts common English words/acronyms into natural Japanese katakana
/// before passing text to Japanese TTS engines (such as Kokoro Japanese or Apple Speech).
enum SpeechTextPreprocessor {
    static let llmDirectionPromptEnabledKey = "irodori.llmDirectionPromptEnabled"

    static var isLLMDirectionPromptEnabled: Bool {
        UserDefaults.standard.object(forKey: llmDirectionPromptEnabledKey) as? Bool ?? true
    }

    static let irodoriDirectionSystemPrompt = """
    音声合成（Irodori-TTS v5）の演技ディレクションとして、必要な場面だけ以下の英語タグを本文に自然に含められます（多用せず1〜2箇所まで、閉じタグは正確に。タグは必ずそのまま半角英語で書き、カタカナや日本語に翻訳・音訳しないでください）：
    - 話し方（文頭に置く）: [warm, smiling tone]（にこやかに）, [cheerful, energetic]（元気に）, [gentle, reassuring]（優しく）, [playful, teasing]（からかうように）, [shy, hesitant]（照れながら）, [startled, breathy]（びっくりして）, [sad, subdued]（しょんぼり）, [calm, measured narration]（落ち着いた語り）
    - 声質・強調（語句や文を囲む）: <whisper>…</whisper>（ささやき）, <soft>…</soft>（優しく小さめ）, <slow>…</slow>（ゆっくり）, <fast>…</fast>（早口）, <emphasis>…</emphasis>（強調）
    - 息・笑い・間（途中に置く）: [soft breathy giggle]（小さく笑う）, [soft breathy chuckle]（くすっと笑う）, [soft breathy sigh]（ため息）, [brief pause]（短い間）
    """

    private static let irodoriMarkupPattern =
        #"(?i)</?\s*(?:whisper|soft|slow|fast|forceful|emphasis|stress|giggle|chuckle|sigh|pause|happy|sad|angry|excited|gentle|calm|warm|playful|shy)\s*>|\[(?!n\])[a-zA-Z][a-zA-Z0-9 ,.'’!?\-/:]*\]"#

    /// Catches full-width/XML-like stray TTS tags (e.g. `<warm, smiling tone>`, `<warm,スミリング トネ>`, `<soft,ため息>`, `＜whisper＞`, `［優しく］`)
    /// as well as unclosed corrupted tag prefixes like `<calm,ムイースレド ンアーラション ` produced by small LLMs.
    private static let strayDisplayTagPattern =
        #"(?i)[<＜]\s*/?\s*(?:warm|calm|soft|slow|fast|whisper|emphasis|stress|forceful|cheerful|gentle|playful|shy|startled|sad|brief|happy|angry|excited|giggle|chuckle|sigh|pause)[^>\n＞]{0,48}[>＞]|[<＜]\s*/?\s*[a-zA-Z][a-zA-Z0-9_\- ,.'’!?\-/:]{1,56}\s*[>＞]|[<＜]\s*(?:warm|calm|soft|cheerful|gentle|playful|shy|startled|sad)\s*,\s*[ァ-ヶー・\s]{2,28}|[\[［][^\]］\n]{1,36}(?:トーン|ナレーション|ささやき|優しく|元気に|照れ|笑|ため息|短い間|強調|ゆっくり|早口|スミリング|メジャ|ムイース|whisper|soft|slow|fast|emphasis|pause|giggle|chuckle|sigh|tone|narration|energetic|reassuring|teasing|hesitant|breathy|subdued)[^\]］\n]{0,20}[\]］]"#

    /// Catches LLM-transliterated Japanese/katakana stage directions inside brackets
    /// (e.g. `[カーム，メジャー，ナレーション]`, `[ソフト・ブレスぃ・チャクル]`).
    private static let transliteratedDirectionPattern =
        #"[\[［][^\]］]{0,40}(?:カーム|メジャー|ナレーション|ソフト|ブレス|チャクル|ギグル|サイ|ウォーム|スマイリング|トーン|チアフル|エナジェティック|ジェントル|プレイフル|シャイ|ポーズ|ウィスパー|ストレス|エンファシス)[^\]］]{0,40}[\]］]"#

    static func stripIrodoriMarkup(_ text: String) -> String {
        text.replacingOccurrences(of: irodoriMarkupPattern, with: "", options: .regularExpression)
            .replacingOccurrences(of: transliteratedDirectionPattern, with: "", options: .regularExpression)
            .replacingOccurrences(of: strayDisplayTagPattern, with: "", options: .regularExpression)
            .replacingOccurrences(of: "\\s{2,}", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func prepare(_ text: String, language: String, preserveIrodoriMarkup: Bool = false) -> String {
        prepareWithEmotion(text, language: language, preserveIrodoriMarkup: preserveIrodoriMarkup).spokenText
    }

    /// Extracts emotion from kaomoji/emoji/annotations and returns clean TTS-ready text.
    /// When `preserveIrodoriMarkup` is true, official Irodori-TTS v5 inline direction tags
    /// (`<whisper>...</whisper>`, `[warm, smiling tone]`, `[soft breathy giggle]`, etc.) are preserved intact.
    static func prepareWithEmotion(
        _ text: String,
        language: String,
        preserveIrodoriMarkup: Bool = false
    ) -> SpeechPreparedSegment {
        let emotion = detectEmotion(in: text)

        var working = text
        var savedTags: [String] = []
        if preserveIrodoriMarkup, let regex = try? NSRegularExpression(pattern: irodoriMarkupPattern) {
            let ns = working as NSString
            let matches = regex.matches(in: working, range: NSRange(location: 0, length: ns.length))
            if !matches.isEmpty {
                let mutable = NSMutableString(string: working)
                for (offset, match) in matches.reversed().enumerated() {
                    let tag = ns.substring(with: match.range)
                    let idx = matches.count - 1 - offset
                    let token = "\u{E000}\(idx)\u{E001}"
                    mutable.replaceCharacters(in: match.range, with: token)
                    savedTags.insert(tag, at: 0)
                }
                working = mutable as String
            }
        }

        var cleaned = stripMarkdown(working)
        cleaned = cleaned.replacingOccurrences(of: transliteratedDirectionPattern, with: "", options: .regularExpression)
        cleaned = cleaned.replacingOccurrences(of: strayDisplayTagPattern, with: "", options: .regularExpression)
        cleaned = stripStageDirectionsAndKaomoji(cleaned)
        cleaned = stripEmojis(cleaned)
        if language == "ja" {
            // Do not katakana-convert unclosed/split English stage-direction fragments like "[calm, measured".
            let hasBracketFragment = cleaned.contains("[") || cleaned.contains("]") || cleaned.contains("<") || cleaned.contains(">")
            if !hasBracketFragment {
                cleaned = convertEnglishToKatakana(cleaned)
            }
        }
        for (idx, tag) in savedTags.enumerated() {
            cleaned = cleaned.replacingOccurrences(of: "\u{E000}\(idx)\u{E001}", with: tag)
        }
        if preserveIrodoriMarkup {
            // Remove stray ASCII spaces or newline-converted periods immediately after opening/inline tags.
            cleaned = cleaned
                .replacingOccurrences(of: #"(\[[a-zA-Z][a-zA-Z ,.'’!?-]*\])[。 ]+"#, with: "$1", options: .regularExpression)
                .replacingOccurrences(of: #"(<(?:whisper|soft|slow|fast|forceful|emphasis|stress)>)[。 ]+"#, with: "$1", options: .regularExpression)
        }
        cleaned = cleaned
            .replacingOccurrences(of: "。{2,}", with: "。", options: .regularExpression)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return SpeechPreparedSegment(spokenText: cleaned, emotion: emotion)
    }

    /// Cleans markdown noise and inline TTS tags for on-screen chat display while preserving kaomoji and emojis.
    static func cleanForDisplay(_ text: String) -> String {
        var result = text
        result = result.replacingOccurrences(of: "<think>[\\s\\S]*?</think>", with: "", options: .regularExpression)
        result = result.replacingOccurrences(of: "<\\|thought>[\\s\\S]*?<thought\\|>", with: "", options: .regularExpression)
        result = stripIrodoriMarkup(result)
        result = result.replacingOccurrences(of: "\\[([^\\]]+)\\]\\([^\\)]+\\)", with: "$1", options: .regularExpression)
        result = result.replacingOccurrences(of: "(?m)^\\s{0,3}#{1,6}\\s*", with: "", options: .regularExpression)
        result = result.replacingOccurrences(of: "\\*\\*([^*]+)\\*\\*", with: "$1", options: .regularExpression)
        result = result.replacingOccurrences(of: "__([^_]+)__", with: "$1", options: .regularExpression)
        result = result.replacingOccurrences(of: "`([^`]+)`", with: "$1", options: .regularExpression)
        result = result.replacingOccurrences(of: "(?m)^\\s*[-*]\\s+", with: "・", options: .regularExpression)
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func detectEmotion(in text: String) -> SpeechEmotion {
        let lower = text.lowercased()
        // Priority order: explicit annotations & strong emotional kaomoji/emoji
        let excitedCues = ["🎉", "✨", "🤩", "🥳", "🔥", "😆", "わくわく", "ワクワク", "元気に", "興奮", "[excited]", "(excited)", "やったー", "すごい！"]
        if excitedCues.contains(where: { text.contains($0) || lower.contains($0) }) {
            return .excited
        }
        let surprisedCues = ["😮", "😲", "😱", "🤯", "！？", "?!", "驚い", "びっくり", "(ﾟдﾟ)", "(°д°)", "Σ(", "[surprised]", "(surprised)"]
        if surprisedCues.contains(where: { text.contains($0) || lower.contains($0) }) {
            return .surprised
        }
        let angryCues = ["😠", "😡", "💢", "😤", "怒り", "イライラ", "むっと", "(#ﾟДﾟ)", "(`Д´)", "[angry]", "(angry)"]
        if angryCues.contains(where: { text.contains($0) || lower.contains($0) }) {
            return .angry
        }
        let sadCues = ["😢", "😭", "😞", "😔", "🥺", "💧", "悲し", "しょんぼり", "残念", "申し訳", "(´・ω・`)", "(´;ω;`)", "(t_t)", "(;_;)", "(>_<)", "[sad]", "(sad)"]
        if sadCues.contains(where: { text.contains($0) || lower.contains($0) }) {
            return .sad
        }
        let gentleCues = ["☺️", "🥰", "😌", "🙏", "💕", "優しく", "照れ", "微笑", "小声", "ほっこり", "[gentle]", "(gentle)"]
        if gentleCues.contains(where: { text.contains($0) || lower.contains($0) }) {
            return .gentle
        }
        let happyCues = ["😊", "😁", "😄", "😃", "😉", "🎶", "♪", "嬉し", "楽し", "笑顔", "(笑)", "（笑）", "^▽^", "^o^", "^^", "^ω^", "´▽`", "≧▽≦", "[happy]", "(happy)", "[smile]"]
        if happyCues.contains(where: { text.contains($0) || lower.contains($0) }) {
            return .happy
        }
        return .neutral
    }

    private static func stripStageDirectionsAndKaomoji(_ text: String) -> String {
        var result = text
        // Remove explicit emotion/action tags like [happy], [smile], (嬉しそうに), （笑）
        result = result.replacingOccurrences(
            of: "\\[(?:happy|sad|angry|excited|surprised|gentle|smile|laugh|sigh|whisper|neutral)[^\\]]*\\]",
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )
        result = result.replacingOccurrences(
            of: "[（(][^）)\\n]{1,14}(?:笑|嬉し|楽し|悲し|怒|驚|優し|照れ|微笑|小声|元気|興奮|わくわく|しょんぼり|ため息|うなず)[^）)\\n]{0,8}[）)]",
            with: "",
            options: .regularExpression
        )
        // Remove Japanese kaomoji wrapped in parentheses containing symbol/face glyphs
        result = result.replacingOccurrences(
            of: "[（(][^)）\\n]{1,20}[▽ωдДﾟ°・∀｀´^><;T_\\*☆♪♡][^)）\\n]{0,20}[）)]",
            with: "",
            options: .regularExpression
        )
        // Remove standalone shorthand kaomoji like ^^, ^-^, T_T, ;_;, m(_ _)m, ♪, ☆
        result = result.replacingOccurrences(
            of: "(?:m\\(_\\s*_\\)m|\\^[_-]?\\^|T_T|;_;|[♪♫♬★☆♡♥]+)",
            with: "",
            options: .regularExpression
        )
        return result
    }

    private static func stripEmojis(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if scalar.properties.isEmojiPresentation
                || (v >= 0x1F300 && v <= 0x1FAFF)
                || (v >= 0x2600 && v <= 0x27BF)
                || v == 0xFE0F || v == 0x200D {
                continue
            }
            scalars.append(scalar)
        }
        return String(scalars)
    }

    private static func stripMarkdown(_ text: String) -> String {
        var result = text
        // Remove thinking blocks if any remain
        result = result.replacingOccurrences(of: "<think>[\\s\\S]*?</think>", with: "", options: .regularExpression)
        result = result.replacingOccurrences(of: "<\\|thought>[\\s\\S]*?<thought\\|>", with: "", options: .regularExpression)
        // Markdown links [label](url) -> label
        result = result.replacingOccurrences(of: "\\[([^\\]]+)\\]\\([^\\)]+\\)", with: "$1", options: .regularExpression)
        // Bare URLs
        result = result.replacingOccurrences(of: "https?://\\S+", with: "", options: .regularExpression)
        // Code blocks / inline code / bold / italic / headers / numbered & bullet lists
        result = result.replacingOccurrences(of: "```[\\s\\S]*?```", with: "", options: .regularExpression)
        result = result.replacingOccurrences(of: "(?m)^\\s{0,3}#{1,6}\\s*", with: "", options: .regularExpression)
        result = result.replacingOccurrences(of: "(?m)^\\s*\\d+[\\.\\)]\\s+", with: "", options: .regularExpression)
        result = result.replacingOccurrences(of: "(?m)^\\s*[-*•・]+\\s+", with: "", options: .regularExpression)
        result = result.replacingOccurrences(of: "[*_`~|>]", with: "", options: .regularExpression)
        // Replace newlines with Japanese pause punctuation
        result = result.replacingOccurrences(of: "\\n+", with: "。", options: .regularExpression)
        result = result.replacingOccurrences(of: "。{2,}", with: "。", options: .regularExpression)
        return result
    }

    private static func convertEnglishToKatakana(_ text: String) -> String {
        var result = text

        // Multi-word phrases first
        for (phrase, reading) in phraseDictionary {
            result = result.replacingOccurrences(of: phrase, with: reading, options: .caseInsensitive)
        }

        // Replace individual ASCII word tokens (letters, optional internal hyphens/apostrophes)
        let pattern = "[A-Za-z][A-Za-z0-9'-]*"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return result }
        let nsText = result as NSString
        let matches = regex.matches(in: result, range: NSRange(location: 0, length: nsText.length))
        guard !matches.isEmpty else { return result }

        let mutable = NSMutableString(string: result)
        for match in matches.reversed() {
            let token = nsText.substring(with: match.range)
            let converted = convertToken(token)
            mutable.replaceCharacters(in: match.range, with: converted)
        }
        return mutable as String
    }

    private static func convertToken(_ token: String) -> String {
        let lower = token.lowercased()
        if let exact = wordDictionary[lower] {
            return exact
        }
        // Handle trailing plural 's' or 'ed' / 'ing' for known words
        if lower.hasSuffix("s"), lower.count > 3, let stem = wordDictionary[String(lower.dropLast())] {
            return stem + "ズ"
        }

        // Pure uppercase short acronyms (e.g. API, SDK, ROS, OOM, QAT) -> spell in katakana letters
        let lettersOnly = token.filter(\.isLetter)
        if !lettersOnly.isEmpty && lettersOnly.count <= 5 && lettersOnly == lettersOnly.uppercased() {
            return token.map { char in
                if let reading = letterReadings[char] { return reading }
                return String(char)
            }.joined()
        }

        // Fallback phonetic approximation for unknown English words
        return approximateKatakana(lower)
    }

    private static func approximateKatakana(_ word: String) -> String {
        var s = word
        let rules: [(String, String)] = [
            ("tion", "ション"), ("sion", "ジョン"), ("ment", "メント"),
            ("ness", "ネス"), ("able", "エイブル"), ("ible", "イブル"),
            ("ight", "アイト"), ("ough", "オー"), ("ph", "フ"),
            ("ch", "チ"), ("sh", "シュ"), ("th", "ス"), ("ck", "ック"),
            ("qu", "ク"), ("ng", "ング"), ("ee", "イー"), ("oo", "ウー"),
            ("ea", "イー"), ("ai", "エイ"), ("ay", "エイ"), ("ou", "アウ"),
            ("ow", "オー"), ("er", "アー"), ("or", "オー"), ("ar", "アー"),
            ("al", "アル"), ("le", "ル"), ("ka", "カ"), ("ki", "キ"),
            ("ku", "ク"), ("ke", "ケ"), ("ko", "コ"), ("ca", "カ"),
            ("co", "コ"), ("cu", "ク"), ("ce", "セ"), ("ci", "シ"),
            ("sa", "サ"), ("si", "シ"), ("su", "ス"), ("se", "セ"),
            ("so", "ソ"), ("ta", "タ"), ("ti", "ティ"), ("tu", "ツ"),
            ("te", "テ"), ("to", "ト"), ("na", "ナ"), ("ni", "ニ"),
            ("nu", "ヌ"), ("ne", "ネ"), ("no", "ノ"), ("ha", "ハ"),
            ("hi", "ヒ"), ("hu", "フ"), ("he", "ヘ"), ("ho", "ホ"),
            ("fa", "ファ"), ("fi", "フィ"), ("fu", "フ"), ("fe", "フェ"),
            ("fo", "フォ"), ("ma", "マ"), ("mi", "ミ"), ("mu", "ム"),
            ("me", "メ"), ("mo", "モ"), ("ya", "ヤ"), ("yu", "ユ"),
            ("yo", "ヨ"), ("ra", "ラ"), ("ri", "リ"), ("ru", "ル"),
            ("re", "レ"), ("ro", "ロ"), ("la", "ラ"), ("li", "リ"),
            ("lu", "ル"), ("le", "レ"), ("lo", "ロ"), ("wa", "ワ"),
            ("wi", "ウィ"), ("we", "ウェ"), ("wo", "ウォ"), ("ga", "ガ"),
            ("gi", "ギ"), ("gu", "グ"), ("ge", "ゲ"), ("go", "ゴ"),
            ("za", "ザ"), ("zi", "ジ"), ("zu", "ズ"), ("ze", "ゼ"),
            ("zo", "ゾ"), ("ja", "ジャ"), ("ji", "ジ"), ("ju", "ジュ"),
            ("je", "ジェ"), ("jo", "ジョ"), ("da", "ダ"), ("di", "ディ"),
            ("du", "ドゥ"), ("de", "デ"), ("do", "ド"), ("ba", "バ"),
            ("bi", "ビ"), ("bu", "ブ"), ("be", "ベ"), ("bo", "ボ"),
            ("pa", "パ"), ("pi", "ピ"), ("pu", "プ"), ("pe", "ペ"),
            ("po", "ポ"), ("va", "ヴァ"), ("vi", "ヴィ"), ("vu", "ヴ"),
            ("ve", "ヴェ"), ("vo", "ヴォ")
        ]
        for (src, dst) in rules {
            s = s.replacingOccurrences(of: src, with: dst)
        }
        let singles: [Character: String] = [
            "a": "ア", "i": "イ", "u": "ウ", "e": "エ", "o": "オ",
            "k": "ク", "c": "ク", "s": "ス", "t": "ト", "n": "ン",
            "h": "フ", "f": "フ", "m": "ム", "y": "イ", "r": "ル",
            "l": "ル", "w": "ウ", "g": "グ", "z": "ズ", "j": "ジ",
            "d": "ド", "b": "ブ", "p": "プ", "v": "ヴ", "x": "クス",
            "q": "ク", "-": "ー", "'": ""
        ]
        return s.map { singles[$0] ?? String($0) }.joined()
    }

    private static let letterReadings: [Character: String] = [
        "A": "エー", "B": "ビー", "C": "シー", "D": "ディー", "E": "イー",
        "F": "エフ", "G": "ジー", "H": "エイチ", "I": "アイ", "J": "ジェー",
        "K": "ケー", "L": "エル", "M": "エム", "N": "エヌ", "O": "オー",
        "P": "ピー", "Q": "キュー", "R": "アール", "S": "エス", "T": "ティー",
        "U": "ユー", "V": "ブイ", "W": "ダブリュー", "X": "エックス", "Y": "ワイ",
        "Z": "ゼット"
    ]

    private static let phraseDictionary: [(String, String)] = [
        ("hugging face", "ハギングフェイス"),
        ("full-duplex", "フルデュプレックス"),
        ("full duplex", "フルデュプレックス"),
        ("core ml", "コアエムエル"),
        ("thank you", "サンキュー"),
        ("good morning", "グッドモーニング"),
        ("good night", "グッドナイト"),
        ("wi-fi", "ワイファイ"),
        ("open ai", "オープンエーアイ"),
        ("chat gpt", "チャットジーピーティー"),
        ("app store", "アップストア"),
        ("test flight", "テストフライト"),
        ("llama.cpp", "ラマシーピーピー"),
        ("speech.cpp", "スピーチシーピーピー")
    ]

    private static let wordDictionary: [String: String] = [
        // AI / Tech
        "ai": "エーアイ", "llm": "エルエルエム", "asr": "エーエスアール", "tts": "ティーティーエス",
        "gpu": "ジーピーユー", "cpu": "シーピーユー", "ane": "エーエヌイー", "ram": "ラム",
        "gguf": "ジージーユーエフ", "mlx": "エムエルエックス", "qat": "キューエーティー",
        "api": "エーピーアイ", "sdk": "エスディーケー", "ui": "ユーアイ", "ux": "ユーエックス",
        "gui": "ジーユーアイ", "cli": "シーエルアイ", "usb": "ユーエスビー", "pc": "ピーシー",
        "os": "オーエス", "ios": "アイオーエス", "macos": "マックオーエス", "oom": "オーオーエム",
        "ros": "ロス", "kv": "ケーブイ", "wav": "ワブ", "pcm": "ピーシーエム",
        "json": "ジェイソン", "html": "エイチティーエムエル", "css": "シーエスエス",
        "http": "エイチティーティーピー", "url": "ユーアールエル", "wifi": "ワイファイ",
        "bluetooth": "ブルートゥース", "docker": "ドッカー", "linux": "リナックス",
        "ubuntu": "ウブントゥ", "python": "パイソン", "swift": "スウィフト", "swiftui": "スウィフトユーアイ",
        "xcode": "エックスコード", "metal": "メタル", "github": "ギットハブ", "git": "ギット",
        "testflight": "テストフライト", "iphone": "アイフォン", "ipad": "アイパッド",
        "mac": "マック", "apple": "アップル", "google": "グーグル", "microsoft": "マイクロソフト",
        "openai": "オープンエーアイ", "gemini": "ジェミニ", "gemma": "ジェマ", "qwen": "クウェン",
        "llama": "ラマ", "whisper": "ウィスパー", "whisperkit": "ウィスパーキット",
        "kokoro": "ココロ", "pockettts": "ポケットティーティーエス", "haru": "ハル",
        "lfm": "エルエフエム", "phi": "ファイ", "claude": "クロード", "gpt": "ジーピーティー",
        "model": "モデル", "token": "トークン", "prompt": "プロンプト", "memory": "メモリ",
        "cache": "キャッシュ", "audio": "オーディオ", "voice": "ボイス", "speech": "スピーチ",
        "text": "テキスト", "chat": "チャット", "server": "サーバー", "client": "クライアント",
        "cloud": "クラウド", "local": "ローカル", "offline": "オフライン", "online": "オンライン",
        "app": "アプリ", "code": "コード", "data": "データ", "file": "ファイル",
        "error": "エラー", "test": "テスト", "build": "ビルド", "debug": "デバッグ",
        "update": "アップデート", "download": "ダウンロード", "upload": "アップロード",
        "stream": "ストリーム", "streaming": "ストリーミング", "preset": "プリセット",
        "system": "システム", "setting": "セッティング", "mode": "モード", "speed": "スピード",
        // Common everyday English
        "ok": "オーケー", "okay": "オーケー", "yes": "イエス", "no": "ノー",
        "hello": "ハロー", "hi": "ハイ", "bye": "バイ", "thanks": "サンクス",
        "sorry": "ソーリー", "please": "プリーズ", "welcome": "ウェルカム",
        "nice": "ナイス", "good": "グッド", "great": "グレート", "cool": "クール",
        "music": "ミュージック", "coffee": "コーヒー", "tea": "ティー", "lunch": "ランチ",
        "dinner": "ディナー", "breakfast": "ブレックファスト", "weather": "ウェザー",
        "news": "ニュース", "sports": "スポーツ", "game": "ゲーム", "movie": "ムービー",
        "anime": "アニメ", "camera": "カメラ", "photo": "フォト", "video": "ビデオ",
        "time": "タイム", "today": "トゥデイ", "tomorrow": "トゥモロー", "check": "チェック",
        "start": "スタート", "stop": "ストップ", "next": "ネクスト", "back": "バック",
        "new": "ニュー", "free": "フリー", "pro": "プロ", "mini": "ミニ", "max": "マックス",
        "turbo": "ターボ", "fast": "ファースト", "smart": "スマート", "auto": "オート"
    ]
}
