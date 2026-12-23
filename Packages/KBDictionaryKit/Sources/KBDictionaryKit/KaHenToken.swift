/// One token of 来る, the ka-hen verb, judged by its own verb rather than by the noun 来.
///
/// The analysis splits 来て into 来[き]<来る> + て, so the surface reaching the validator is
/// often the bare 来, and JMdict lists 来 as a word of its own (らい). The stem's reading
/// changes with the conjugation (き in 来た and 来ます, こ in 来ない and 来い, く in 来る and
/// 来れば), which the kana-tail transfer from 来る+くる cannot produce. Without this rule
/// step 3 of `ReadingValidator.detailed` called the correct き and こ impossible and showed
/// らい over every 来て, 来た and 来ない.
///
/// Keyed to 来る alone. The base is 来る, or a compound ending in 来る with kana right before
/// the 来 (やって来る, 持って来る). 出来る is excluded, as is every base whose 来 follows a kanji:
/// there 来 is part of another word's stem (でき), not the verb.
struct KaHenToken {
    /// The readings the stem takes across the conjugation: き, こ and く.
    static let stemReadings = ["き", "こ", "く"]

    /// The stem reading each okurigana tail determines, used only to REPAIR a reading that
    /// is not ka-hen. Corroboration is wider: any kana tail after き, こ or く is kept (来られる,
    /// 来させる, 来たら), and a tail missing from this table is never guessed at.
    static let stemByTail: [String: String] = [
        "た": "き", "て": "き", "ます": "き",
        "ない": "こ", "よう": "こ", "い": "こ",
        "る": "く", "れば": "く"
    ]

    /// The base form as the analysis gave it (来る, やって来る).
    let base: String
    /// The base's text before its 来る: empty for 来る itself, やって for やって来る.
    let prefix: String
    /// What the surface carries before the 来: empty when the token starts at the verb's 来
    /// (来, 来た, or the 来 split off やって来る), the prefix when it spells the whole compound.
    let head: String
    /// The kana after the 来, in hiragana: た for 来た, empty for a bare 来.
    let tail: String

    /// Nil when the base is not 来る or a compound ending in it, or when the surface is not
    /// that verb's text: 来 followed by kana only, optionally after the compound's prefix.
    init?(surface: String, base: String) {
        guard base.hasSuffix("来る") else { return nil }
        let prefix = String(base.dropLast(2))
        if let last = prefix.last, !Self.isKana(last) { return nil }
        for head in prefix.isEmpty ? [""] : ["", prefix] where surface.hasPrefix(head + "来") {
            let tail = surface.dropFirst(head.count + 1)
            guard tail.allSatisfy(Self.isKana) else { continue }
            self.base = base
            self.prefix = prefix
            self.head = head
            self.tail = ReadingValidator.hiragana(String(tail))
            return
        }
        return nil
    }

    /// The token starts at the verb's 来, so the reading is the stem's plus the tail.
    var startsAtStem: Bool { head.isEmpty }

    /// Whether `reading` (hiragana) is き, こ or く over the 来, followed by the tail, after
    /// the head's reading when the surface spells the whole compound. The head is read from
    /// the dictionary's readings of the compound (持って来る もってくる gives もって), or as
    /// itself when it is kana (やって); a head neither gives cannot be corroborated.
    func corroborates(_ reading: String, baseReadings: () -> [String]) -> Bool {
        let headReadings = startsAtStem ? [""] : headReadings(baseReadings())
        return headReadings.contains { headReading in
            Self.stemReadings.contains { headReading + $0 + tail == reading }
        }
    }

    /// The reading the surface determines for a token of 来る itself, or nil when it does not
    /// determine one: a bare 来, a tail outside `stemByTail`, or a compound base.
    var repairReading: String? {
        guard prefix.isEmpty, startsAtStem, let stem = Self.stemByTail[tail] else { return nil }
        return stem + tail
    }

    private func headReadings(_ baseReadings: [String]) -> [String] {
        var readings = baseReadings.map(ReadingValidator.hiragana)
            .filter { $0.hasSuffix("くる") }
            .map { String($0.dropLast(2)) }
        if head.allSatisfy(Self.isKana) { readings.append(ReadingValidator.hiragana(head)) }
        return readings
    }

    /// Hiragana and katakana, including the prolonged sound mark.
    private static func isKana(_ char: Character) -> Bool {
        char.unicodeScalars.allSatisfy { (0x3041...0x309F).contains($0.value) || (0x30A0...0x30FF).contains($0.value) }
    }
}
