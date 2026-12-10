import Testing
@testable import BackcountryAI

struct SpokenAnswerTests {
    @Test func stepsAreReadAsSteps() {
        let text = "Here's what to do:\n1. Stop and **rest** [1].\n2. Drink water [1, 2]\n3) Go down 300 m."
        #expect(SpokenAnswer.parts(text, finished: true) == [
            "Here's what to do:",
            "Step 1. Stop and rest.",
            "Step 2. Drink water.",
            "Step 3. Go down 300 m.",
        ])
    }

    @Test func markdownAndCitationsAreDropped() {
        let text = "## Treat it\n- Keep them *warm* and `dry` [3]\n- See [the card](scout://card/1) [1,2]\n__Never__ rub frostbite."
        #expect(SpokenAnswer.parts(text, finished: true) == [
            "Treat it.",
            "Keep them warm and dry.",
            "See the card.",
            "Never rub frostbite.",
        ])
    }

    @Test func keepsUnderscoresInsideWords() {
        #expect(SpokenAnswer.sentence("Open my_notes now") == "Open my_notes now.")
    }

    @Test func troubleshootingQuestionIsReadButNotItsOptions() {
        let text = "1. Check the fuel [1].\nAsk: Does the engine turn over? [Yes, it cranks | No, nothing]"
        #expect(SpokenAnswer.parts(text, finished: true) == [
            "Step 1. Check the fuel.",
            "Does the engine turn over?",
        ])
    }

    @Test func whileWritingTheLastPartWaits() {
        let partial = "1. Stop and rest.\n2. Drink wa"
        #expect(SpokenAnswer.parts(partial, finished: false) == ["Step 1. Stop and rest."])
        #expect(SpokenAnswer.parts("1. Stop", finished: false).isEmpty)
        #expect(SpokenAnswer.parts(partial + "ter.", finished: true).count == 2)
    }

    @Test func generalLabelIsNotRead() {
        let text = "Not from the library: Storms build fast in the afternoon."
        #expect(SpokenAnswer.text(text) == "Storms build fast in the afternoon.")
    }

    @Test func emptyStepsAreSkipped() {
        #expect(SpokenAnswer.parts("1. [1]\n2. Splint it", finished: true) == ["Step 2. Splint it."])
    }
}
