import Foundation
import Testing
@testable import KBDictionaryKit

/// A dictionary fake for the validator's injectable seam: verdicts must derive from
/// injected knowledge, not from anything hardcoded against the bundled seed.
private struct FakeDictionary: ReadingDictionary {
    var readingsByForm: [String: [String]] = [:]
    var segmentationByPair: [String: String] = [:]  // "form|reading" → raw segmentation

    func readings(forForm form: String) -> [String] { readingsByForm[form] ?? [] }

    func furiganaSegments(form: String, reading: String) -> [FuriganaSpan] {
        guard let raw = segmentationByPair["\(form)|\(reading)"] else { return [] }
        return JmdictFuriganaParser.spans(segmentation: raw, formLength: form.count) ?? []
    }
}

/// Anti-hardcoding: a made-up form absent from the bundled seed drives all three
/// verdicts purely from the injected fake's knowledge.
struct ReadingValidatorSeamTests {
    // 犬猫語 is not a real word and not in any seed/full dictionary.
    private let fake = FakeDictionary(
        readingsByForm: ["犬猫語": ["けんびょうご"]],
        segmentationByPair: ["犬猫語|けんびょうご": "0:けん;1:びょう;2:ご"]
    )

    @Test func injectedKnowledgeYieldsConsistent() {
        let validator = ReadingValidator(dictionary: fake)
        let verdict = validator.validate(surface: "犬猫語", baseForm: nil, ojtReading: "けんびょうご")
        #expect(verdict == .consistent(segmentation: [
            FuriganaSpan(range: 0..<1, kana: "けん"),
            FuriganaSpan(range: 1..<2, kana: "びょう"),
            FuriganaSpan(range: 2..<3, kana: "ご")
        ]))
    }

    @Test func injectedKnowledgeYieldsImpossibleWithRepair() {
        let validator = ReadingValidator(dictionary: fake)
        let verdict = validator.validate(surface: "犬猫語", baseForm: nil, ojtReading: "いぬねこご")
        let repair = ReadingRepair(reading: "けんびょうご", segmentation: [
            FuriganaSpan(range: 0..<1, kana: "けん"),
            FuriganaSpan(range: 1..<2, kana: "びょう"),
            FuriganaSpan(range: 2..<3, kana: "ご")
        ])
        #expect(verdict == .impossible(repair: repair))
    }

    @Test func emptyFakeYieldsUnknown() {
        let validator = ReadingValidator(dictionary: FakeDictionary())
        let verdict = validator.validate(surface: "犬猫語", baseForm: nil, ojtReading: "けんびょうご")
        #expect(verdict == .unknown)
    }

    /// Hot-path laziness: deriving baseForm costs a second OpenJTalk frontend pass, so
    /// the closure variant must not evaluate it when the exact-form check already hits.
    @Test func directHitNeverEvaluatesBaseForm() {
        let validator = ReadingValidator(dictionary: fake)
        var evaluated = false
        let verdict = validator.validate(surface: "犬猫語", ojtReading: "けんびょうご",
                                         baseForm: { evaluated = true; return nil })
        #expect(verdict != .unknown)
        #expect(!evaluated)
    }

    /// …and a miss still consults it (行った-style inflected corroboration).
    @Test func missEvaluatesBaseFormLazily() {
        let inflectable = FakeDictionary(readingsByForm: ["行く": ["いく"]])
        let validator = ReadingValidator(dictionary: inflectable)
        var evaluated = false
        let verdict = validator.validate(surface: "行った", ojtReading: "いった",
                                         baseForm: { evaluated = true; return "行く" })
        #expect(verdict == .consistent(segmentation: nil))
        #expect(evaluated)
    }
}

/// Policy safety against the bundled seed: trust OpenJTalk's contextual choices,
/// never override an inflected surface, keep hands off unknown forms.
@Suite(.enabled(if: DictionaryTestSupport.seedIsAvailable))
struct ReadingValidatorSafetyTests {
    private let validator = ReadingValidator(
        dictionary: JMDictStore(databaseURL: JMDictStore.bundledSeedURL)
    )

    @Test func contextualReadingsOfInflectedIkuAreConsistent() {
        // 行った is legitimately いった (行く) or おこなった (行う) — both corroborated.
        #expect(validator.validate(surface: "行った", baseForm: "行く", ojtReading: "いった")
            == .consistent(segmentation: nil))
        #expect(validator.validate(surface: "行った", baseForm: "行う", ojtReading: "おこなった")
            == .consistent(segmentation: nil))
    }

    @Test func kaHenSurfaceIsNeverOverridden() {
        // 来た=きた, but base 来る=くる: the base kana must not poison the surface check.
        let verdict = validator.validate(surface: "来た", baseForm: "来る", ojtReading: "きた")
        if case .impossible = verdict {
            Issue.record("来た+きた must never be impossible (got \(verdict))")
        }
        // Judged by its own verb: き over a ka-hen stem is corroborated, with no spans to borrow.
        #expect(verdict == .consistent(segmentation: nil))
    }

    @Test func kanaOnlySurfacesAreNeverImpossible() {
        for (surface, reading) in [("する", "する"), ("コーヒー", "コーヒー")] {
            let verdict = validator.validate(surface: surface, baseForm: nil, ojtReading: reading)
            if case .impossible = verdict {
                Issue.record("\(surface) is kana-only and must never be impossible")
            }
        }
    }

    @Test func unknownKanjiSurfaceIsLeftAlone() {
        let verdict = validator.validate(surface: "鄭寧", baseForm: "鄭寧", ojtReading: "ていねい")
        #expect(verdict == .unknown)
    }

    @Test func katakanaOjtReadingNormalizesForComparison() {
        // OpenJTalk pron is katakana; corroboration must still hit はいる.
        let verdict = validator.validate(surface: "這入る", baseForm: "這入る", ojtReading: "ハイル")
        #expect(verdict == .consistent(segmentation: [
            FuriganaSpan(range: 0..<1, kana: "は"),
            FuriganaSpan(range: 1..<2, kana: "い"),
            FuriganaSpan(range: 2..<3, kana: nil)
        ]))
    }
}

/// Repair cases against the bundled seed: exact-form dictionary hits whose reading
/// matches nothing JMdict lists get overridden with the dictionary reading.
@Suite(.enabled(if: DictionaryTestSupport.seedIsAvailable))
struct ReadingValidatorRepairTests {
    private let validator = ReadingValidator(
        dictionary: JMDictStore(databaseURL: JMDictStore.bundledSeedURL)
    )

    @Test func garbledHairuIsRepairedWithSegmentation() {
        // OpenJTalk's dictionary lacks 這入る and mangles the reading.
        let verdict = validator.validate(surface: "這入る", baseForm: "這入る", ojtReading: "しゃにゅうる")
        let repair = ReadingRepair(reading: "はいる", segmentation: [
            FuriganaSpan(range: 0..<1, kana: "は"),
            FuriganaSpan(range: 1..<2, kana: "い"),
            FuriganaSpan(range: 2..<3, kana: nil)
        ])
        #expect(verdict == .impossible(repair: repair))
    }

    @Test func yukueIsRepairedWithSegmentation() {
        let verdict = validator.validate(surface: "行衛", baseForm: "行衛", ojtReading: "ゆきえ")
        let repair = ReadingRepair(reading: "ゆくえ", segmentation: [
            FuriganaSpan(range: 0..<1, kana: "ゆく"),
            FuriganaSpan(range: 1..<2, kana: "え")
        ])
        #expect(verdict == .impossible(repair: repair))
    }

    @Test func muyamiVariantRepairsReadingWithoutBorrowedSegmentation() {
        // 無暗 resolves to むやみ through the 無闇/無暗 entry_form variant, but has no
        // JmdictFurigana row of its own — the sibling 無闇's segmentation must NOT be
        // borrowed, so the repair carries reading only.
        let verdict = validator.validate(surface: "無暗", baseForm: "無暗", ojtReading: "むくら")
        #expect(verdict == .impossible(repair: ReadingRepair(reading: "むやみ", segmentation: nil)))
    }
}

/// 来 judged by its own verb. The analysis splits 来て into 来[き]<来る> + て, so the surface
/// that reaches the validator is the bare 来, which JMdict lists as a word of its own (らい).
/// The ka-hen transfer (来る+くる) can never produce き or こ, so without a rule for the verb
/// step 3 called every correct reading impossible and showed らい over 来て, 来た, 来ない.
struct ReadingValidatorKaHenTests {
    private let validator = ReadingValidator(dictionary: FakeDictionary(
        readingsByForm: ["来": ["らい"], "来る": ["くる"],
                         "来月": ["らいげつ"], "以来": ["いらい"], "将来": ["しょうらい"],
                         "やって来る": ["やってくる"], "持って来る": ["もってくる"]],
        segmentationByPair: ["来る|くる": "0:く"]
    ))

    private func verdict(_ surface: String, _ reading: String, base: String?) -> ReadingVerdict {
        validator.validate(surface: surface, baseForm: base, ojtReading: reading)
    }

    private func isImpossible(_ verdict: ReadingVerdict) -> Bool {
        if case .impossible = verdict { return true }
        return false
    }

    @Test(arguments: ["き", "こ", "く", "キ"])
    func bareStemOfTheVerbKeepsItsReading(reading: String) {
        #expect(verdict("来", reading, base: "来る") == .consistent(segmentation: nil))
    }

    @Test func bareStemWithoutTheVerbIsStillTheNoun() {
        // No base, or the analysis saying 来 is its own word: today's behaviour, らい wins.
        let repair = ReadingRepair(reading: "らい", segmentation: nil)
        #expect(verdict("来", "き", base: nil) == .impossible(repair: repair))
        #expect(verdict("来", "き", base: "来") == .impossible(repair: repair))
        #expect(verdict("来", "らい", base: "来") == .consistent(segmentation: nil))
    }

    @Test(arguments: [("来た", "きた"), ("来て", "きて"), ("来ます", "きます"), ("来ない", "こない"),
                      ("来られる", "こられる"), ("来させる", "こさせる"), ("来い", "こい"),
                      ("来よう", "こよう"), ("来れば", "くれば")])
    func stemWithOkuriganaKeepsItsReading(surface: String, reading: String) {
        #expect(verdict(surface, reading, base: "来る") == .consistent(segmentation: nil))
    }

    @Test func compoundsEndingInTheVerbAreCorroborated() {
        #expect(verdict("来", "き", base: "やって来る") == .consistent(segmentation: nil))
        #expect(verdict("持って来た", "もってきた", base: "持って来る") == .consistent(segmentation: nil))
        // The prefix must still read as the dictionary says, and 来 as the verb.
        #expect(verdict("持って来た", "じってきた", base: "持って来る") != .consistent(segmentation: nil))
        #expect(verdict("持って来た", "もってらいた", base: "持って来る") != .consistent(segmentation: nil))
    }

    @Test func notTheVerbIsUnchanged() {
        #expect(verdict("来月", "らいげつ", base: "来月") == .consistent(segmentation: nil))
        #expect(verdict("以来", "いらい", base: "以来") == .consistent(segmentation: nil))
        #expect(verdict("将来", "しょうらい", base: "将来") == .consistent(segmentation: nil))
        #expect(verdict("来月", "きげつ", base: "来月")
            == .impossible(repair: ReadingRepair(reading: "らいげつ", segmentation: nil)))
    }

    @Test func dekiruIsNotKaHen() {
        let dekiru = ReadingValidator(dictionary: FakeDictionary(
            readingsByForm: ["出来": ["でき"], "出来る": ["できる"]]))
        #expect(dekiru.validate(surface: "出来", baseForm: "出来る", ojtReading: "でき")
            == .consistent(segmentation: nil))
        #expect(dekiru.validate(surface: "出来", baseForm: "出来る", ojtReading: "でこ")
            == .impossible(repair: ReadingRepair(reading: "でき", segmentation: nil)))
    }

    @Test(arguments: [("来た", "らいた", "きた"), ("来て", "らいて", "きて"), ("来ます", "らいます", "きます"),
                      ("来ない", "らいない", "こない"), ("来よう", "らいよう", "こよう"), ("来い", "らいい", "こい"),
                      ("来れば", "らいれば", "くれば")])
    func wrongVerbReadingIsRepairedFromTheSurface(surface: String, reading: String, repaired: String) {
        #expect(verdict(surface, reading, base: "来る")
            == .impossible(repair: ReadingRepair(reading: repaired, segmentation: nil)))
    }

    @Test func repairCarriesTheExactPairsSpans() {
        let spans = [FuriganaSpan(range: 0..<1, kana: "く"), FuriganaSpan(range: 1..<2, kana: nil)]
        #expect(verdict("来る", "らいる", base: "来る")
            == .impossible(repair: ReadingRepair(reading: "くる", segmentation: spans)))
    }

    @Test(arguments: [("来たら", "らいたら"), ("来られる", "らいられる"), ("来", "らい"), ("来", "くる"), ("来", "ら")])
    func nothingIsGuessedWithoutASurfaceToGoBy(surface: String, reading: String) {
        let result = verdict(surface, reading, base: "来る")
        #expect(!isImpossible(result), "\(surface)/\(reading) must not be overridden (got \(result))")
    }

    @Test func regularVerbsAreNotLoosened() {
        // The き/こ/く acceptance belongs to 来る alone: 行 read こ under 行く stays impossible.
        let iku = ReadingValidator(dictionary: FakeDictionary(
            readingsByForm: ["行": ["ぎょう", "こう"], "行く": ["いく"]]))
        #expect(isImpossible(iku.validate(surface: "行", baseForm: "行く", ojtReading: "こ")))
    }
}
