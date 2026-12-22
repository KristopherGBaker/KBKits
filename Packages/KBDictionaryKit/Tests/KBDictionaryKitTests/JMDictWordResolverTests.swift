import Foundation
import Testing
@testable import KBDictionaryKit

/// A fixture dictionary: exact form matches over a fixed list, in list order.
private struct FixtureStorage: JMDictStorage {
    let all: [JMDictEntry]
    var isReady: Bool { true }
    func entries(matchingForm form: String, limit: Int) -> [JMDictEntry] {
        Array(all.filter { $0.kanjiForms.contains(form) || $0.kanaForms.contains(form) }.prefix(limit))
    }
    func englishGloss(forKatakana form: String) -> String? { nil }
    func kanaReadings(forForm form: String) -> [String] {
        entries(matchingForm: form, limit: 9).flatMap(\.kanaForms)
    }
    func kanaReadings(forKanjiFormsStartingWith prefix: String, limit: Int) -> [String] { [] }
    func furiganaSegmentation(form: String, reading: String) -> String? { nil }
}

/// The fixture dictionary, also writing down every form it is asked for.
private final class RecordingStorage: JMDictStorage, @unchecked Sendable {
    private let fixture: FixtureStorage
    private let lock = NSLock()
    private var forms: [String] = []

    init(_ entries: [JMDictEntry]) { fixture = FixtureStorage(all: entries) }

    var requestedForms: [String] { lock.withLock { forms } }
    var isReady: Bool { true }
    func entries(matchingForm form: String, limit: Int) -> [JMDictEntry] {
        lock.withLock { forms.append(form) }
        return fixture.entries(matchingForm: form, limit: limit)
    }
    func englishGloss(forKatakana form: String) -> String? { nil }
    func kanaReadings(forForm form: String) -> [String] { [] }
    func kanaReadings(forKanjiFormsStartingWith prefix: String, limit: Int) -> [String] { [] }
    func furiganaSegmentation(form: String, reading: String) -> String? { nil }
}

/// One fixture entry: an optional kanji form, a kana form, one part of speech and one gloss.
private struct Row {
    let kanji: String?
    let kana: String
    let pos: String
    let gloss: String
}

/// `JMDictWordResolver` against a handful of real-shaped entries held in memory, so the suite needs
/// neither SQLite nor a full JMdict and runs wherever the package builds.
@Suite("JMDict word resolver")
struct JMDictWordResolverTests {
    private static func entries(_ rows: [Row]) -> [JMDictEntry] {
        rows.enumerated().map { index, row in
            JMDictEntry(id: index, kanjiForms: row.kanji.map { [$0] } ?? [], kanaForms: [row.kana],
                        senses: [JMDictSense(pos: [row.pos], glosses: [row.gloss])])
        }
    }

    private static func resolver(_ rows: [Row]) -> JMDictWordResolver {
        JMDictWordResolver(store: JMDictStore(storage: FixtureStorage(all: entries(rows))))
    }

    private static let rows: [Row] = [
        Row(kanji: "地球", kana: "ちきゅう", pos: "n", gloss: "Earth"),
        Row(kanji: "温暖", kana: "おんだん", pos: "adj-na", gloss: "warm"),
        Row(kanji: "化", kana: "か", pos: "suf", gloss: "-ization"),
        Row(kanji: "地球温暖化", kana: "ちきゅうおんだんか", pos: "n", gloss: "global warming"),
        Row(kanji: "読む", kana: "よむ", pos: "v5m", gloss: "to read"),
        Row(kanji: "売れる", kana: "うれる", pos: "v1", gloss: "to sell well"),
        Row(kanji: "際", kana: "きわ", pos: "n", gloss: "edge"),
        Row(kanji: "際", kana: "さい", pos: "n", gloss: "occasion"),
        Row(kanji: "羽", kana: "は", pos: "n", gloss: "feather"),
        Row(kanji: nil, kana: "は", pos: "prt", gloss: "topic marker"),
        Row(kanji: "今日", kana: "きょう", pos: "n", gloss: "today"),
        Row(kanji: "今日は", kana: "こんにちは", pos: "int", gloss: "hello"),
        Row(kanji: "成る", kana: "なる", pos: "v5r", gloss: "to become"),
        Row(kanji: "梨", kana: "なる", pos: "n", gloss: "decoy"),
        Row(kanji: nil, kana: "かねない", pos: "exp", gloss: "quite capable of"),
        Row(kanji: "鐘", kana: "かね", pos: "n", gloss: "bell"),
        Row(kanji: "本", kana: "ほん", pos: "n", gloss: "book"),
        Row(kanji: "球", kana: "きゅう", pos: "n", gloss: "ball"),
        Row(kanji: "購買", kana: "こうばい", pos: "n", gloss: "purchase"),
        Row(kanji: "意欲", kana: "いよく", pos: "n", gloss: "will"),
        Row(kanji: nil, kana: "に", pos: "prt", gloss: "at"),
        Row(kanji: nil, kana: "から", pos: "prt", gloss: "from"),
        Row(kanji: nil, kana: "と", pos: "prt", gloss: "and"),
        Row(kanji: nil, kana: "だ", pos: "cop", gloss: "be"),
        Row(kanji: "体", kana: "からだ", pos: "n", gloss: "body"),
        Row(kanji: nil, kana: "にあたって", pos: "exp", gloss: "on the occasion of"),
        Row(kanji: nil, kana: "からといって", pos: "exp", gloss: "just because"),
        Row(kanji: "当たる", kana: "あたる", pos: "v5r", gloss: "to hit"),
        // 或る before 有る, so 有る coming first is the ranking's doing, not the fixture's order.
        Row(kanji: "或る", kana: "ある", pos: "adj-pn", gloss: "a certain"),
        Row(kanji: "有る", kana: "ある", pos: "v5r-i", gloss: "to exist"),
        Row(kanji: "見る", kana: "みる", pos: "v1", gloss: "to see"),
        // Verbs a conjugated form can't tell apart without its reading. Where two share a spelling, the
        // one a careless ranking would pick comes first.
        Row(kanji: "通う", kana: "かよう", pos: "v5u", gloss: "to commute"),
        Row(kanji: "通る", kana: "とおる", pos: "v5r", gloss: "to pass through"),
        Row(kanji: "行く", kana: "いく", pos: "v5k-s", gloss: "to go"),
        Row(kanji: "行う", kana: "おこなう", pos: "v5u", gloss: "to carry out"),
        Row(kanji: "開く", kana: "ひらく", pos: "v5k", gloss: "to open out"),
        Row(kanji: "開く", kana: "あく", pos: "v5k", gloss: "to open"),
        Row(kanji: "降る", kana: "くだる", pos: "v5r", gloss: "to descend"),
        Row(kanji: "降る", kana: "ふる", pos: "v5r", gloss: "to fall"),
        Row(kanji: "空く", kana: "すく", pos: "v5k", gloss: "to be uncrowded"),
        Row(kanji: "空く", kana: "あく", pos: "v5k", gloss: "to become vacant")
    ]

    private let resolver = Self.resolver(Self.rows)

    private static func tokens(_ pieces: [(String, String?)]) -> [JMDictWordResolver.Token] {
        pieces.map { JMDictWordResolver.Token(surface: $0.0, reading: $0.1) }
    }

    private static func firstGlosses(_ entries: [JMDictEntry]) -> [String]? { entries.first?.senses.first?.glosses }

    // MARK: - Compounds

    @Test("Any part of a compound opens the whole word, with its parts")
    func anyPartOfACompoundOpensTheWholeWord() throws {
        let sentence = Self.tokens([("地球", "ちきゅう"), ("温暖", "おんだん"), ("化", "か"), ("は", nil)])
        for index in 0..<3 {
            let match = try #require(resolver.resolve(sentence, tapped: index))
            #expect(match.form == "地球温暖化")
            #expect(Self.firstGlosses(match.entries) == ["global warming"])
            #expect(match.tokenRange == 0..<3)
            #expect(match.parts.map(\.form) == ["地球", "温暖", "化"])
            #expect(match.parts.map(\.tokenRange) == [0..<1, 1..<2, 2..<3])
            #expect(match.parts.map { Self.firstGlosses($0.entries) } == [["Earth"], ["warm"], ["-ization"]])
        }
    }

    @Test("は after a compound is the particle, not 羽")
    func particleAfterACompoundIsTheParticle() throws {
        let sentence = Self.tokens([("地球", "ちきゅう"), ("温暖", "おんだん"), ("化", "か"), ("は", nil)])
        let match = try #require(resolver.resolve(sentence, tapped: 3))
        #expect(match.tokenRange == 3..<4)
        let first = try #require(match.entries.first)
        #expect(first.kanjiForms.isEmpty)
        #expect(first.senses.first?.glosses == ["topic marker"])
        let feather = try #require(match.entries.firstIndex { $0.kanjiForms == ["羽"] })
        #expect(feather > 0)
    }

    @Test("A compound with no entry gives the tapped part")
    func compoundWithNoEntryGivesTheTappedPart() throws {
        let sentence = Self.tokens([("購買", nil), ("意欲", nil)])
        let first = try #require(resolver.resolve(sentence, tapped: 0))
        #expect(first.form == "購買")
        #expect(first.tokenRange == 0..<1)
        #expect(first.parts == [])
        let second = try #require(resolver.resolve(sentence, tapped: 1))
        #expect(second.form == "意欲")
        #expect(second.tokenRange == 1..<2)
        #expect(second.parts == [])
    }

    // MARK: - Conjugation and grammar

    @Test("Conjugation is undone across tokens")
    func undoesConjugationAcrossTokens() throws {
        let read = Self.tokens([("本", "ほん"), ("を", nil), ("読ん", "よ"), ("で", nil), ("いる", nil)])
        let verb = try #require(resolver.resolve(read, tapped: 2))
        #expect(verb.form == "読む")
        #expect(verb.tokenRange == 2..<4)
        #expect(Self.firstGlosses(verb.entries) == ["to read"])
        #expect(verb.parts == [])
        let book = try #require(resolver.resolve(read, tapped: 0))
        #expect(book.form == "本")
        #expect(book.tokenRange == 0..<1)

        // The package README's example.
        let example: [JMDictWordResolver.Token] = [
            .init(surface: "本", reading: "ほん"), .init(surface: "を"),
            .init(surface: "読ん", reading: "よ", partOfSpeech: "動詞"), .init(surface: "で")
        ]
        let documented = try #require(resolver.resolve(example, tapped: 2))
        #expect(documented.form == "読む")
        #expect(documented.tokenRange == 2..<4)

        let became = Self.tokens([("なっ", nil), ("た", nil)])
        let stem = try #require(resolver.resolve(became, tapped: 0))
        #expect(stem.form == "なる")
        #expect(Self.firstGlosses(stem.entries) == ["to become"], "not the 梨 decoy")
    }

    @Test("The reading in context chooses between homographs")
    func readingChoosesBetweenHomographs() throws {
        let occasion = try #require(resolver.resolve(Self.tokens([("際", "さい"), ("は", nil)]), tapped: 0))
        #expect(occasion.entries.map { $0.senses.first?.glosses ?? [] } == [["occasion"], ["edge"]])
        let edge = try #require(resolver.resolve(Self.tokens([("際", "きわ"), ("は", nil)]), tapped: 0))
        #expect(edge.entries.map { $0.senses.first?.glosses ?? [] } == [["edge"], ["occasion"]])
    }

    @Test("A particle does not end a kanji word: 今日 + は is not こんにちは")
    func particleDoesNotEndAKanjiWord() throws {
        let match = try #require(resolver.resolve(Self.tokens([("今日", "きょう"), ("は", nil)]), tapped: 0))
        #expect(Self.firstGlosses(match.entries) == ["today"])
        #expect(match.tokenRange == 0..<1)
    }

    @Test("Kana grammar is an entry, but a noun spelled by kana neighbours is not")
    func kanaGrammarIsAnEntryButKanaNounsAreNot() throws {
        let capable = try #require(resolver.resolve(Self.tokens([("かね", nil), ("ない", nil)]), tapped: 0))
        #expect(capable.form == "かねない")
        #expect(capable.tokenRange == 0..<2)

        let occasion = Self.tokens([("に", nil), ("あたっ", nil), ("て", nil)])
        for index in 0..<3 {
            let match = try #require(resolver.resolve(occasion, tapped: index))
            #expect(match.form == "にあたって")
            #expect(match.tokenRange == 0..<3)
        }

        let because = Self.tokens([("から", nil), ("と", nil), ("いっ", nil), ("て", nil)])
        for index in [0, 2] {
            let match = try #require(resolver.resolve(because, tapped: index))
            #expect(match.form == "からといって")
            #expect(match.tokenRange == 0..<4)
        }

        let from = try #require(resolver.resolve(Self.tokens([("から", nil), ("だ", nil)]), tapped: 0))
        #expect(from.form == "から")
        #expect(from.entries.first?.senses.first?.pos == ["prt"])
        #expect(from.tokenRange == 0..<1)
        #expect(!from.entries.contains { $0.kanjiForms == ["体"] })
    }

    // MARK: - Nothing invented

    @Test("No entry means no resolution")
    func noEntryMeansNoResolution() {
        #expect(resolver.resolve(Self.tokens([("球読", nil)]), tapped: 0) == nil)

        let empty = JMDictWordResolver(store: JMDictStore(storage: EmptyJMDictStorage()))
        let sentence = Self.tokens([("地球", "ちきゅう"), ("温暖", "おんだん"), ("化", "か"), ("は", nil)])
        for index in sentence.indices {
            #expect(empty.resolve(sentence, tapped: index) == nil)
        }

        let comma = Self.tokens([("地球", "ちきゅう"), ("、", nil), ("温暖", "おんだん")])
        #expect(resolver.resolve(comma, tapped: 1) == nil)
        #expect(resolver.resolve(comma, tapped: -1) == nil)
        #expect(resolver.resolve(comma, tapped: comma.count) == nil)
        #expect(resolver.resolve([], tapped: 0) == nil)
    }

    @Test("Punctuation and spaces end a run", arguments: ["、", " "])
    func wordsStopAtPunctuationAndSpaces(separator: String) throws {
        let split = Self.tokens([("地球", "ちきゅう"), (separator, nil), ("温暖", "おんだん"), ("化", "か")])
        let earth = try #require(resolver.resolve(split, tapped: 0))
        #expect(earth.form == "地球")
        #expect(earth.tokenRange == 0..<1)
        let warm = try #require(resolver.resolve(split, tapped: 2))
        #expect(warm.form != "地球温暖化")
        #expect(warm.tokenRange.lowerBound >= 2 && warm.tokenRange.upperBound <= 4)
    }

    // MARK: - Token fields

    @Test("The lemma reaches the dictionary form")
    func lemmaReachesTheDictionaryForm() throws {
        let seen = try #require(resolver.resolve([.init(surface: "見", reading: "み", lemma: "見る")], tapped: 0))
        #expect(seen.form == "見る")
        #expect(Self.firstGlosses(seen.entries) == ["to see"])
        #expect(resolver.resolve([.init(surface: "見", reading: "み")], tapped: 0) == nil)
    }

    @Test("The part of speech ranks entries", arguments: [nil, "連体詞", "adj-pn", "連体詞,*,*,*"] as [String?])
    func partOfSpeechRanksEntries(partOfSpeech: String?) throws {
        let match = try #require(resolver.resolve([.init(surface: "ある", partOfSpeech: partOfSpeech)], tapped: 0))
        #expect(match.entries.map(\.kanjiForms) == (partOfSpeech == nil ? [["有る"], ["或る"]] : [["或る"], ["有る"]]))
    }

    @Test("The reading beats the part of speech, which beats dictionary order")
    func readingThenPartOfSpeechThenDictionaryOrder() throws {
        let resolver = Self.resolver([
            Row(kanji: "上手", kana: "うわて", pos: "n", gloss: "B wrong"),
            Row(kanji: "上手", kana: "うわて", pos: "adj-na", gloss: "B right"),
            Row(kanji: "上手", kana: "じょうず", pos: "n", gloss: "A wrong"),
            Row(kanji: "上手", kana: "じょうず", pos: "adj-na", gloss: "A right")
        ])
        let glosses: (JMDictWordResolver.Resolution) -> [String] = {
            $0.entries.compactMap(\.senses.first?.glosses.first)
        }
        let read = try #require(resolver.resolve([.init(surface: "上手", reading: "じょうず", partOfSpeech: "形状詞")],
                                                 tapped: 0))
        #expect(glosses(read) == ["A right", "A wrong", "B right", "B wrong"])
        let unread = try #require(resolver.resolve([.init(surface: "上手", partOfSpeech: "形状詞")], tapped: 0))
        #expect(glosses(unread) == ["B right", "A right", "B wrong", "A wrong"])
        let katakana = try #require(resolver.resolve([.init(surface: "上手", reading: "ジョウズ", partOfSpeech: "adj-na")],
                                                     tapped: 0))
        #expect(glosses(katakana) == ["A right", "A wrong", "B right", "B wrong"])
    }

    // MARK: - Bounds

    @Test("Lookups are bounded in length and in tokens before the tap")
    func lookupsAreBounded() throws {
        let surfaces = ["一二", "三四", "五六", "七八", "九十", "百千", "万億", "兆京", "上下", "左右"]
        let storage = RecordingStorage(Self.entries([
            Row(kanji: surfaces[4...8].joined(), kana: "ながい", pos: "n", gloss: "ten characters"),
            Row(kanji: surfaces[3...8].joined(), kana: "もっとながい", pos: "n", gloss: "twelve characters")
        ]))
        let resolver = JMDictWordResolver(store: JMDictStore(storage: storage))
        let match = try #require(resolver.resolve(surfaces.map { .init(surface: $0) }, tapped: 8))
        #expect(match.tokenRange == 4..<9)
        #expect(JMDictWordResolver.maximumLength == 12)
        #expect(JMDictWordResolver.maximumTokensBefore == 4)
        let forms = storage.requestedForms
        #expect(!forms.isEmpty)
        #expect(forms.allSatisfy { $0.count <= 12 })
        #expect(!forms.contains { form in surfaces[0...3].contains { form.contains($0) } })

        // Tapped mid-sentence, twenty characters of neighbours are in reach; still no form over 12.
        let middle = RecordingStorage([])
        let unmatched = JMDictWordResolver(store: JMDictStore(storage: middle))
        #expect(unmatched.resolve(surfaces.map { .init(surface: $0) }, tapped: 4) == nil)
        #expect(middle.requestedForms.contains { $0.count == 12 })
        #expect(middle.requestedForms.allSatisfy { $0.count <= 12 })
    }
}

// MARK: - Conjugated forms and the scope of a part of speech

extension JMDictWordResolverTests {
    /// A stem token, its reading with okurigana, and the verb that reading means.
    struct Conjugated: Sendable, CustomTestStringConvertible {
        let stem: String
        let reading: String
        let form: String
        let gloss: String
        var testDescription: String { "\(stem) read \(reading) is \(form) (\(gloss))" }
    }

    @Test("The reading picks the verb behind a conjugated form", arguments: [
        Conjugated(stem: "通っ", reading: "かよっ", form: "通う", gloss: "to commute"),
        Conjugated(stem: "通っ", reading: "とおっ", form: "通る", gloss: "to pass through"),
        Conjugated(stem: "行っ", reading: "おこなっ", form: "行う", gloss: "to carry out"),
        Conjugated(stem: "行っ", reading: "いっ", form: "行く", gloss: "to go"),
        Conjugated(stem: "開い", reading: "あい", form: "開く", gloss: "to open"),
        Conjugated(stem: "開い", reading: "ひらい", form: "開く", gloss: "to open out"),
        Conjugated(stem: "降っ", reading: "ふっ", form: "降る", gloss: "to fall"),
        Conjugated(stem: "空い", reading: "すい", form: "空く", gloss: "to be uncrowded"),
        Conjugated(stem: "空い", reading: "あい", form: "空く", gloss: "to become vacant"),
        Conjugated(stem: "行っ", reading: "オコナッ", form: "行う", gloss: "to carry out")
    ])
    func readingPicksTheVerbBehindAConjugatedForm(_ verb: Conjugated) throws {
        let match = try #require(resolver.resolve(Self.tokens([(verb.stem, verb.reading), ("た", nil)]), tapped: 0))
        #expect(match.form == verb.form)
        #expect(match.tokenRange == 0..<2)
        #expect(Self.firstGlosses(match.entries) == [verb.gloss])
        #expect(match.entries.count >= 2, "the other verbs follow, ranked")
    }

    @Test("Without a reading, the most specific deinflection still comes first")
    func conjugatedFormWithoutAReadingKeepsTheDeinflectorsOrder() throws {
        let went = try #require(resolver.resolve(Self.tokens([("行っ", nil), ("た", nil)]), tapped: 0))
        #expect(went.form == "行く")
        #expect(went.entries.map(\.kanjiForms) == [["行く"], ["行う"]])
        let passed = try #require(resolver.resolve(Self.tokens([("通っ", nil), ("た", nil)]), tapped: 0))
        #expect(passed.form == "通う")
        #expect(passed.entries.map(\.kanjiForms) == [["通う"], ["通る"]])
        // A reading that is only the kanji's (よ for 読ん) still works, as does a whole conjugated token.
        let read = try #require(resolver.resolve(Self.tokens([("読ん", "よ"), ("で", nil)]), tapped: 0))
        #expect(read.form == "読む")
        let fell = try #require(resolver.resolve(Self.tokens([("降った", "ふった")]), tapped: 0))
        #expect(Self.firstGlosses(fell.entries) == ["to fall"])
    }

    @Test("A lemma's reading is compared without the surface's okurigana")
    func lemmaReadingDropsTheOkurigana() throws {
        let opened = try #require(resolver.resolve([.init(surface: "開い", reading: "ひらい", lemma: "開く")], tapped: 0))
        #expect(opened.form == "開く")
        #expect(Self.firstGlosses(opened.entries) == ["to open out"])
        let vacant = try #require(resolver.resolve([.init(surface: "開い", reading: "あい", lemma: "開く")], tapped: 0))
        #expect(Self.firstGlosses(vacant.entries) == ["to open"])
    }

    @Test("A part of speech does not rank a compound", arguments: [nil, "名詞", "n", "形状詞", "adj-na"] as [String?])
    func partOfSpeechDoesNotRankACompound(partOfSpeech: String?) throws {
        let resolver = Self.resolver([
            Row(kanji: "日本語", kana: "にほんご", pos: "adj-na", gloss: "listed first"),
            Row(kanji: "日本語", kana: "にほんご", pos: "n", gloss: "listed second")
        ])
        let sentence = [
            JMDictWordResolver.Token(surface: "日本", reading: "にほん", partOfSpeech: partOfSpeech),
            JMDictWordResolver.Token(surface: "語", reading: "ご", partOfSpeech: partOfSpeech)
        ]
        for index in sentence.indices {
            let match = try #require(resolver.resolve(sentence, tapped: index))
            #expect(match.form == "日本語")
            #expect(match.tokenRange == 0..<2)
            #expect(match.entries.compactMap(\.senses.first?.glosses.first) == ["listed first", "listed second"])
        }
    }
}
