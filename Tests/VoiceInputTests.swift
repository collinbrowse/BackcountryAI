import Foundation
import Testing
@testable import BackcountryAI

struct SpokenTranscriptTests {
    @Test func aGuessIsReplacedAsTheModelHearsMore() {
        var t = Transcript()
        t.add("my friend", final: false)
        t.add("my friend is shiv", final: false)
        #expect(t.text == "my friend is shiv")
    }

    @Test func settledWordsStayAndTheGuessFollowsThem() {
        var t = Transcript()
        t.add("My friend is shivering.", final: true)
        t.add("what do", final: false)
        #expect(t.text == "My friend is shivering. what do")
        t.add("What do I do?", final: true)
        #expect(t.text == "My friend is shivering. What do I do?")
    }

    @Test func nothingHeardIsEmpty() {
        var t = Transcript()
        #expect(t.isEmpty)
        t.add("  ", final: false)
        #expect(t.isEmpty)
    }
}

struct VocabularyTests {
    @Test func includesCardTopicsAndGearOnceEach() {
        let words = Vocabulary.words
        #expect(words.contains("Katadyn"))
        #expect(words.contains(FieldCard.all[0].title))
        #expect(Set(words.map { $0.lowercased() }).count == words.count)
    }
}
