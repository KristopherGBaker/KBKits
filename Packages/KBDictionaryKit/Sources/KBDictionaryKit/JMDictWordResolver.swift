import Foundation

/// Finds the JMdict entries a learner means when they tap one token of a sentence.
///
/// A tokenizer cuts text finer than a dictionary does (地球・温暖・化, 読ん・で), so the longest entry
/// covering the tapped token wins, with conjugation undone across tokens, the way a pop-up dictionary
/// works. The reading in context then ranks entries that share a form (際 read さい, not きわ), and a
/// token's part of speech, when given, ranks the entries of that token's own word further.
///
/// Only the dictionary decides: when no entry matches, ``resolve(_:tapped:)`` returns `nil` rather
/// than a meaning pieced together from the kanji. Lookups go through ``JMDictStore``, so a store
/// backed by `EmptyJMDictStorage` (a platform with no dictionary yet) resolves nothing.
public struct JMDictWordResolver: Sendable {
    /// One token of the sentence, as a tokenizer produced it.
    public struct Token: Sendable, Hashable {
        /// The text as written in the sentence: 読ん, 地球, は.
        public var surface: String
        /// The reading of `surface` in this context, in hiragana or katakana (よ for 読ん, さい for 際).
        public var reading: String?
        /// The dictionary form the tokenizer gives (見る for 見), tried before the surface.
        public var lemma: String?
        /// The part of speech: an IPADIC or UniDic label, of which only the top level counts (名詞,
        /// 動詞, 連体詞, or 名詞,一般 and 名詞-普通名詞-一般), or a JMdict code (n, v5r, adj-pn).
        ///
        /// It describes this token's own word, so it ranks the entries of a match on this token alone and of
        /// a conjugated form this token starts (読ん tagged 動詞 for 読む). An exact match over several
        /// tokens, a compound or a kana phrase, is ranked by its reading and then dictionary order instead.
        public var partOfSpeech: String?

        /// A token. Only the surface is required; every other field only sharpens the ranking.
        public init(surface: String, reading: String? = nil, lemma: String? = nil, partOfSpeech: String? = nil) {
            self.surface = surface
            self.reading = reading
            self.lemma = lemma
            self.partOfSpeech = partOfSpeech
        }
    }

    /// One word of a compound, with its own entries: 地球 in 地球温暖化.
    public struct Part: Sendable, Hashable {
        /// The dictionary form the part matched.
        public var form: String
        /// The token the part covers, as indices into the caller's array.
        public var tokenRange: Range<Int>
        /// The part's entries, best first. Never empty.
        public var entries: [JMDictEntry]
    }

    /// What a tap resolved to.
    public struct Resolution: Sendable, Hashable {
        /// The dictionary form matched: 地球温暖化 for any of its tokens, 読む for 読ん + で, なる for なっ.
        public var form: String
        /// The entries of `form`, best first for this context. Never empty.
        public var entries: [JMDictEntry]
        /// The tokens the match covers, as indices into the caller's array. It always holds the tapped index.
        public var tokenRange: Range<Int>
        /// For a compound, the entries of the words it is made of, in order; empty otherwise.
        public var parts: [Part]
    }

    /// The longest form, in characters, ever sent to the dictionary for a run of tokens.
    public static let maximumLength = 12
    /// How many tokens before the tapped one a match may start at.
    public static let maximumTokensBefore = 4

    private let store: JMDictStore

    /// A resolver over `store`, which it only reads.
    public init(store: JMDictStore) {
        self.store = store
    }

    /// The entries meant by the token at `index` in `tokens`, or `nil` when the dictionary has none, the
    /// tapped token is only punctuation or whitespace, or `index` is outside `tokens`.
    public func resolve(_ tokens: [Token], tapped index: Int) -> Resolution? {
        guard tokens.indices.contains(index), Self.isWordLike(tokens[index]) else { return nil }
        let run = wordRun(around: index, in: tokens)
        guard let found = longest(covering: index - run.lowerBound, in: Array(tokens[run])) else {
            return single(tokens[index], at: index)
        }
        let range = (run.lowerBound + found.tokenRange.lowerBound)..<(run.lowerBound + found.tokenRange.upperBound)
        return Resolution(form: found.form, entries: found.entries, tokenRange: range,
                          parts: parts(of: range, in: tokens, compound: found.form))
    }
}

// MARK: - Matching

private extension JMDictWordResolver {
    /// The neighbours that could belong to one entry: no punctuation or whitespace in between, at most
    /// `maximumTokensBefore` before, and none starting past `maximumLength` characters after.
    func wordRun(around index: Int, in tokens: [Token]) -> Range<Int> {
        var lower = index
        while lower > 0, index - lower < Self.maximumTokensBefore, Self.isWordLike(tokens[lower - 1]) {
            lower -= 1
        }
        var upper = index + 1
        var reach = tokens[index].surface.count
        while upper < tokens.count, reach < Self.maximumLength, Self.isWordLike(tokens[upper]) {
            reach += tokens[upper].surface.count
            upper += 1
        }
        return lower..<upper
    }

    /// The longest multi-token or conjugated entry that reaches into the token at `position`. Ranges are
    /// relative to `tokens`.
    func longest(covering position: Int, in tokens: [Token]) -> Part? {
        var best: (length: Int, part: Part)?
        for start in 0...position {
            if let found = longest(from: start, covering: position, in: tokens, longerThan: best?.length ?? 0) {
                best = found
            }
        }
        return best?.part
    }

    func longest(from start: Int, covering position: Int, in tokens: [Token],
                 longerThan minimum: Int) -> (length: Int, part: Part)? {
        let first = tokens[start]
        let kanaOnly = !Self.hasKanjiOrKatakana(first.surface)
        let characters = Array(tokens[start...].map(\.surface).joined().prefix(Self.maximumLength))
        // Where each token ends, in characters from `start`.
        var ends: [Int] = []
        for token in tokens[start...] { ends.append((ends.last ?? 0) + token.surface.count) }
        let tappedStart = position == start ? 0 : ends[position - start - 1]
        var length = characters.count
        while length > max(tappedStart, minimum) {
            let form = String(characters.prefix(length))
            let last = ends.firstIndex { $0 >= length } ?? ends.count - 1
            let range = start..<(start + last + 1)
            if ends.contains(length), last > 0, kanaOnly || Self.isPlausibleEnding(tokens[start + last]) {
                let entries = kanaOnly ? phrases(form) : store.lookup(form: form)
                if !entries.isEmpty {
                    // No part of speech: one token's tag doesn't describe a word made of several.
                    let ranked = rank(entries, reading: Self.reading(of: tokens[range]))
                    return (length, Part(form: form, tokenRange: range, entries: ranked))
                }
            }
            if !kanaOnly, length > first.surface.count || last > 0 || first.surface.last.map(Self.isHiragana) == true,
               let conjugated = conjugated(form, first: first) {
                return (length, Part(form: conjugated.form, tokenRange: range, entries: conjugated.entries))
            }
            length -= 1
        }
        return nil
    }

    /// Grammar written in kana (かねない, にあたって) is an entry too, but kana neighbours spell plenty
    /// of nouns by accident (から + だ is not 体), so only expressions and function words count.
    func phrases(_ form: String) -> [JMDictEntry] {
        guard form.count >= 3 else { return [] }
        return store.lookup(form: form).filter { entry in
            entry.senses.contains { $0.pos.contains(where: Self.phraseCodes.contains) }
        }
    }

    /// 読んで → 読む, through `Deinflector`. Only verbs and い-adjectives that keep the written stem
    /// count, so a noun followed by kana isn't mistaken for a conjugated word.
    ///
    /// Every candidate base form is looked up, not just the first that hits, because an ending such as
    /// った fits several verbs (通った is 通う or 通る) and only the reading can tell them apart. Without a
    /// reading, the most specific candidate's entries still come first.
    func conjugated(_ form: String, first: Token) -> (form: String, entries: [JMDictEntry])? {
        guard form.last.map(Self.isHiragana) == true, let lead = form.first,
              store.lookup(form: form, limit: 1).isEmpty else { return nil }
        var seen = Set<Int>()
        let entries = Deinflector.candidates(for: form).flatMap { store.lookup(form: $0) }.filter { entry in
            Self.conjugates(entry) && entry.kanjiForms.contains { $0.first == lead } && seen.insert(entry.id).inserted
        }
        let reading = first.reading.map { Self.stem(of: $0, writtenAs: first.surface) }
        let ranked = rank(entries, reading: reading, readingIsPrefix: true, partOfSpeech: first.partOfSpeech)
        guard let best = ranked.first else { return nil }
        // Of the entry's spellings, the one the text uses.
        let spelling = best.kanjiForms.max { $0.commonPrefix(with: form).count < $1.commonPrefix(with: form).count }
        return (spelling ?? best.headword, ranked)
    }

    /// The tapped token on its own: its lemma, then the dictionary form of a bare stem, then the surface,
    /// and for kana, its deinflected form.
    func single(_ token: Token, at index: Int) -> Resolution? {
        let text = token.surface.trimmingCharacters(in: Self.separators)
        guard !text.isEmpty else { return nil }
        let lemma = token.lemma.flatMap { $0.isEmpty || $0 == text ? nil : $0 }
        for form in [lemma, Self.bareStems[text], text].compactMap(\.self) {
            let entries = store.lookup(form: form)
            guard !entries.isEmpty else { continue }
            // A lemma's reading only starts with the surface's, okurigana aside (通っ とおっ for 通る).
            let reading = form == text ? token.reading : token.reading.map { Self.stem(of: $0, writtenAs: text) }
            let ranked = rank(entries, reading: reading, readingIsPrefix: form != text,
                              kana: Self.hasKanji(form) ? nil : form, partOfSpeech: token.partOfSpeech)
            return Resolution(form: form, entries: ranked, tokenRange: index..<(index + 1), parts: [])
        }
        guard !Self.hasKanji(text) else { return nil }
        let entries = store.lookup(deinflecting: text).filter(Self.conjugates)
        let ranked = rank(entries, reading: nil, partOfSpeech: token.partOfSpeech)
        guard let best = ranked.first else { return nil }
        let folded = JMDictStore.hiragana(text)
        let spelling = best.kanaForms.max { lhs, rhs in
            JMDictStore.hiragana(lhs).commonPrefix(with: folded).count
                < JMDictStore.hiragana(rhs).commonPrefix(with: folded).count
        }
        return Resolution(form: spelling ?? best.headword, entries: ranked, tokenRange: index..<(index + 1), parts: [])
    }

    /// A compound's parts: its kanji or katakana tokens, each resolved alone, when two or more of them
    /// have an entry of their own.
    func parts(of range: Range<Int>, in tokens: [Token], compound: String) -> [Part] {
        let content = range.filter { Self.hasKanjiOrKatakana(tokens[$0].surface) }
        guard content.count > 1 else { return [] }
        let parts = content.compactMap { single(tokens[$0], at: $0) }
            .filter { $0.form != compound }
            .map { Part(form: $0.form, tokenRange: $0.tokenRange, entries: $0.entries) }
        return parts.count > 1 ? parts : []
    }
}

// MARK: - Ranking

private extension JMDictWordResolver {
    /// Entries best first: the in-context reading, then the part of speech, then, for a plain-kana form,
    /// the everyday word over rarer homophones (は is the particle, not 羽), then dictionary order.
    func rank(_ entries: [JMDictEntry], reading: String?, readingIsPrefix: Bool = false,
              kana: String? = nil, partOfSpeech: String? = nil) -> [JMDictEntry] {
        let wanted = kana == nil ? reading.flatMap { $0.isEmpty ? nil : JMDictStore.hiragana($0) } : nil
        let patterns = partOfSpeech.flatMap(Self.partOfSpeechPatterns)
        func score(_ entry: JMDictEntry) -> [Int] {
            let readingMiss = wanted.map { wanted in
                !entry.kanaForms.contains { form in
                    let folded = JMDictStore.hiragana(form)
                    return readingIsPrefix ? folded.hasPrefix(wanted) : folded == wanted
                }
            } ?? false
            let partOfSpeechMiss = patterns.map { !Self.matches(entry, patterns: $0) } ?? false
            return [readingMiss ? 1 : 0, partOfSpeechMiss ? 1 : 0, kana.map { Self.kanaRank(entry, kana: $0) } ?? 0]
        }
        return entries.enumerated()
            .map { (key: score($0.element) + [$0.offset], entry: $0.element) }
            .sorted { $0.key.lexicographicallyPrecedes($1.key) }
            .map(\.entry)
    }

    static func kanaRank(_ entry: JMDictEntry, kana: String) -> Int {
        if let usual = usualKanji[JMDictStore.hiragana(kana)], entry.kanjiForms.contains(usual) { return 0 }
        if entry.kanjiForms.isEmpty, isFunctionWord(entry) { return 1 }
        if isFunctionWord(entry) { return 2 }
        return entry.kanjiForms.isEmpty && entry.kanaForms.contains(kana) ? 3 : 4
    }

    /// The JMdict codes a part-of-speech label stands for; a trailing `*` matches any code with that
    /// prefix. A JMdict code stands for itself, and an unknown tokenizer label for nothing.
    static func partOfSpeechPatterns(_ label: String) -> [String]? {
        let trimmed = label.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        guard trimmed.unicodeScalars.contains(where: { !$0.isASCII }) else { return [trimmed] }
        let top = trimmed.prefix { $0 != "," && $0 != "-" }
        return partOfSpeechCodes[String(top)]
    }

    static func matches(_ entry: JMDictEntry, patterns: [String]) -> Bool {
        entry.senses.contains { sense in
            sense.pos.contains { code in
                patterns.contains { $0.hasSuffix("*") ? code.hasPrefix($0.dropLast()) : code == $0 }
            }
        }
    }

    static let partOfSpeechCodes: [String: [String]] = [
        "名詞": ["n", "n-*", "pn", "num", "ctr"], "代名詞": ["pn"],
        "動詞": ["v1*", "v2*", "v4*", "v5*", "vk", "vn", "vr", "vs-*", "vz"],
        "形容詞": ["adj-i", "adj-ix", "adj-ku", "adj-shiku"],
        "形状詞": ["adj-na", "adj-nari", "adj-t"], "形容動詞": ["adj-na", "adj-nari", "adj-t"],
        "副詞": ["adv", "adv-to"], "連体詞": ["adj-pn"], "接続詞": ["conj"], "感動詞": ["int"],
        "助詞": ["prt"], "助動詞": ["aux", "aux-v", "aux-adj", "cop*"],
        "接頭詞": ["pref", "n-pref"], "接頭辞": ["pref", "n-pref"], "接尾辞": ["suf", "n-suf", "ctr"]
    ]

    /// Everyday words usually written in kana whose dictionary homophones would otherwise come first.
    static let usualKanji: [String: String] = [
        "いる": "居る", "ある": "有る", "なる": "成る", "する": "為る", "できる": "出来る", "よう": "様", "よく": "良く",
        "こと": "事", "もの": "物", "ため": "為", "とき": "時", "ところ": "所", "わけ": "訳", "はず": "筈", "まま": "儘",
        "うち": "内", "くる": "来る", "いく": "行く", "みる": "見る", "いう": "言う", "おく": "置く", "しまう": "仕舞う",
        "もらう": "貰う", "くれる": "呉れる", "その": "其の", "この": "此の", "あの": "彼の", "それ": "其れ", "これ": "此れ",
        "ください": "下さい"
    ]

    /// Stems a tokenizer leaves bare when it splits off て, た or だ, and the word they belong to.
    static let bareStems: [String: String] = [
        "なっ": "なる", "し": "する", "い": "いる", "あっ": "ある", "だっ": "だ", "でし": "です", "いっ": "いく",
        "でき": "できる", "つい": "つく"
    ]

    static let phraseCodes: Set<String> = ["exp", "prt", "conj", "aux", "aux-adj", "aux-v", "suf"]
    static let functionCodes: Set<String> = ["prt", "cop", "conj", "aux", "aux-v", "aux-adj"]

    static func isFunctionWord(_ entry: JMDictEntry) -> Bool {
        entry.senses.first?.pos.contains(where: functionCodes.contains) == true
    }

    static func conjugates(_ entry: JMDictEntry) -> Bool {
        entry.senses.contains { sense in
            sense.pos.contains { $0.hasPrefix("v1") || $0.hasPrefix("v5") || $0.hasPrefix("vk") || $0.hasPrefix("vz")
                || $0 == "adj-i" }
        }
    }
}

// MARK: - Text

private extension JMDictWordResolver {
    static let separators = CharacterSet.punctuationCharacters.union(.whitespacesAndNewlines)

    /// After 今日 a は is almost always the particle, though 今日は is an entry (こんにちは).
    static let particles: Set<String> = ["は", "が", "を", "に", "で", "も", "と", "へ", "や", "の"]

    static func isPlausibleEnding(_ token: Token) -> Bool { !particles.contains(token.surface) }

    static func isWordLike(_ token: Token) -> Bool { !token.surface.trimmingCharacters(in: separators).isEmpty }

    static func reading(of tokens: ArraySlice<Token>) -> String { tokens.map { $0.reading ?? $0.surface }.joined() }

    /// The part of `reading` the kanji cover: the kana the surface ends with are taken off (おこなっ
    /// for 行っ is おこな), so it can start a dictionary form's reading whose okurigana differ (おこなう).
    /// A reading that doesn't end with that kana (よ for 読ん) is left alone.
    static func stem(of reading: String, writtenAs surface: String) -> String {
        let okurigana = JMDictStore.hiragana(String(surface.reversed().prefix(while: isHiragana).reversed()))
        let folded = JMDictStore.hiragana(reading)
        guard !okurigana.isEmpty, folded.count > okurigana.count, folded.hasSuffix(okurigana) else { return reading }
        return String(folded.dropLast(okurigana.count))
    }

    static func isHiragana(_ character: Character) -> Bool {
        character.unicodeScalars.allSatisfy { (0x3041...0x309F).contains($0.value) }
    }

    static func hasKanji(_ text: String) -> Bool {
        text.unicodeScalars.contains {
            (0x4E00...0x9FFF).contains($0.value) || (0x3400...0x4DBF).contains($0.value) || $0.value == 0x3005
        }
    }

    static func hasKanjiOrKatakana(_ text: String) -> Bool {
        hasKanji(text) || text.unicodeScalars.contains { (0x30A1...0x30FA).contains($0.value) }
    }
}
