import Foundation
import Testing
@testable import PoptalkCore

@Suite struct HypPickTests {
    @Test func candidatesAreDistinctAfterNormalisation() {
        // Same words up to case and punctuation: one candidate, in the default's surface form.
        #expect(HypPick.candidates("Send it to Mara.", alternates: ["send it to mara", "Send it to Marah."])
                == ["Send it to Mara.", "Send it to Marah."])
        #expect(HypPick.candidates("Hello there.", alternates: ["hello, there", "Hello there"]) == ["Hello there."])
        // An alternate that heard nothing is no candidate.
        #expect(HypPick.candidates("Hello there.", alternates: ["", " . "]) == ["Hello there."])
        #expect(HypPick.candidates("one", alternates: ["two", "Two.", "three"]) == ["one", "two", "three"])
    }

    // Parakeet Ultra's "U" is "you" where another recognizer heard "you"; elsewhere it may be the letter.
    @Test func aTextersUIsYouWhereAnotherHeardYou() {
        #expect(HypPick.spellingYou(["You coming tonight?", "you coming tonight", "U coming tonight?"])
                == ["You coming tonight?", "you coming tonight", "You coming tonight?"])
        #expect(HypPick.spellingYou(["I'll call you, OK? You know", "I will call u, OK? U know"])[1] == "I will call you, OK? You know")
        #expect(HypPick.spellingYou(["can U help", "can you help"])[0] == "can you help")
        // Not heard as "you" in that place: the letter.
        #expect(HypPick.spellingYou(["Press U to undo.", "Press you to undo."])[0] == "Press you to undo.")
        for texts in [["Press U to undo.", "Press Q to undo."], ["Did you press U", "Did you press it"],
                      ["open the C P U tab", "open the CP U tab", "open the CP you tab"], ["U"], []] {
            #expect(HypPick.spellingYou(texts) == texts)
        }
    }

    // The outcome overlay's lines: recognizers with the same words share one, and the picked one's is marked.
    @Test func candidateGroupsShareALineForTheSameWords() {
        func c(_ model: String, _ text: String, _ picked: Bool = false) -> HypCandidate {
            HypCandidate(model: model, transcript: text, picked: picked)
        }
        #expect(HypPick.groups([c("v2", "ask Marah now"), c("v3", "Ask Marah now."), c("ultra", "ask Mara now", true)]) == [
            PickGroup(label: "v2, v3", text: "ask Marah now", picked: false), PickGroup(label: "Ultra", text: "ask Mara now", picked: true)])
        // The picked recognizer's own text shows for its group, wherever it sits in it.
        #expect(HypPick.groups([c("v2", "one too"), c("v3", "one two"), c("ultra", "One two.", true)]) == [
            PickGroup(label: "v2", text: "one too", picked: false), PickGroup(label: "v3, Ultra", text: "One two.", picked: true)])
        // All agree, or one recognizer: no lines.
        #expect(HypPick.groups([c("v2", "Hello there.", true), c("v3", "hello there")]).isEmpty)
        #expect(HypPick.groups([c("v2", "hello", true)]).isEmpty)
        #expect(HypPick.groups([]).isEmpty)
        #expect(["v2", "v3", "ultra", "bark3Clean", "other"].map(HypPick.shortName) == ["v2", "v3", "Ultra", "Bark 3.0 Clean", "other"])
    }

    @Test func extraModelsComeFromTheHiddenDefault() {
        #expect(HypPick.models("v3, ultra,v2,v3", primary: "v2") == ["v3", "ultra"])
        #expect(HypPick.models(nil, primary: "v2").isEmpty)
        #expect(HypPick.models("", primary: "v2").isEmpty)
    }

    @Test func bestOfRunsTheThreeParakeets() {
        let all = { (_: String) in true }
        #expect(HypPick.recognizers(ModelSettings.bestOf, downloaded: all) == ["v2", "v3", "ultra"])
        #expect(HypPick.recognizers("ultra", downloaded: all) == ["ultra"])
    }

    @Test func bestOfRunsAsV2AloneUntilTheOthersAreDownloaded() {
        #expect(HypPick.recognizers(ModelSettings.bestOf) { _ in false } == ["v2"])
        #expect(HypPick.recognizers(ModelSettings.bestOf) { $0 == "v3" } == ["v2", "v3"])
        #expect(HypPick.recognizers("v3") { _ in false } == ["v3"])  // a single model downloads as it loads
    }

    @Test func choosesArgmaxKeepingTheDefaultWithinTheMargin() {
        #expect(HypPick.choose([-10, -8, -9]) == 1)
        #expect(HypPick.choose([-8, -10, -9]) == 0)
        #expect(HypPick.choose([-8, -8]) == 0)  // a tie keeps the default
        #expect(HypPick.choose([-10, -9, -9]) == 1)  // a tie between alternates: the first
        #expect(HypPick.choose([-10, -8, -9], margin: 2) == 0)  // must beat the default by more than the margin
        #expect(HypPick.choose([-10, -7.5, -9], margin: 2) == 1)
        #expect(HypPick.choose([-10, .nan, -9]) == 2)
        #expect(HypPick.choose([-10]) == 0)
        #expect(HypPick.choose([]) == 0)
    }

    private func pipeline() -> Pipeline {
        Pipeline(complete: { _, _, _, _ in "" },
                 vocabulary: VocabularyStore(url: FileManager.default.temporaryDirectory.appendingPathComponent("poptalk-pick-\(UUID()).json")),
                 cleanupModel: "m", editModel: "m")
    }
    private let screen = ScreenSnapshot(appName: "Notes", windowTitle: "Trip", text: "Packing list for the coast with Mara")

    @Test func picksTheBestScoredCandidate() async {
        let seen = Seen()
        let p = await pipeline().pickHypothesis("please ask Marah about the coast trip today", alternates: [
            "Please ask Marah about the coast trip today.", "please ask Mara about the coast trip today"], context: screen) { model, chats in
            seen.set(chats)
            return chats.map { $0.last!.content.contains("Mara ") ? -5 : -9 }
        }
        #expect(p.text == "please ask Mara about the coast trip today")
        #expect((p.index, p.candidates, p.distinct, p.changed) == (2, 3, 2, true))
        // The chats are the cleanup call's, apart from the transcript.
        let chats = seen.chats
        #expect(chats.count == 2)
        #expect(chats[0] == Pipeline.dictationMessages(model: "m", transcript: "please ask Marah about the coast trip today", context: screen, vocabulary: []))
        #expect(chats[1][0] == chats[0][0])
        #expect(chats[1][1].content.hasSuffix("<transcript>please ask Mara about the coast trip today</transcript>"))
    }

    @Test func keepsTheDefaultWithoutACallOrOnFailure() async {
        let seen = Seen()
        let same = await pipeline().pickHypothesis("Hello there.", alternates: ["hello there"], context: screen) { _, chats in
            seen.set(chats)
            return [0, 1]
        }
        #expect((same.text, same.index, same.candidates, same.distinct, same.changed) == ("Hello there.", 0, 2, 1, false))
        #expect(seen.chats.isEmpty)
        // A texter's "u" is "you": no other hearing to score, and never the picked text.
        let texter = await pipeline().pickHypothesis("are you in", alternates: ["are U in"], context: screen) { _, _ in [-9, -1] }
        #expect(texter.text == "are you in" && texter.distinct == 1)
        let other = await pipeline().pickHypothesis("are you in", alternates: ["are u inn"], context: screen) { _, _ in [-9, -1] }
        #expect(other.text == "are you inn" && other.index == 1)
        let failed = await pipeline().pickHypothesis("one two", alternates: ["one too"], context: screen) { _, _ in throw LLMError(description: "x") }
        #expect((failed.text, failed.changed, failed.distinct) == ("one two", false, 2))
        let short = await pipeline().pickHypothesis("one two", alternates: ["one too"], context: screen) { _, _ in [1] }
        #expect(short.text == "one two")
        let margin = await pipeline().pickHypothesis("one two", alternates: ["one too"], context: screen, margin: 3) { _, _ in [-4, -2] }
        #expect(margin.text == "one two")
    }

    /// Every candidate gets one screen: the one the longest of them would get (#116 drops it for short dictations).
    @Test func candidatesShareAScreen() async {
        let seen = Seen()
        _ = await pipeline().pickHypothesis("ask Mara about it now", alternates: ["ask Mara about it right now"], context: screen) { _, chats in
            seen.set(chats)
            return [0, 0]
        }
        #expect(seen.chats.allSatisfy { $0[1].content.contains("Packing list") })
    }
}

private final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var value: [[ChatMessage]] = []
    var chats: [[ChatMessage]] { lock.withLock { value } }
    func set(_ c: [[ChatMessage]]) { lock.withLock { value = c } }

    // #184: a row per place the recognizers disagree, the picked words first, with a little context.
    @Test func differencesShowOnlyWhereRecognizersDisagree() {
        func c(_ model: String, _ text: String, _ picked: Bool = false) -> HypCandidate {
            HypCandidate(model: model, transcript: text, picked: picked)
        }
        let picked = "Okay, so push the fix and ping the sync channel once the build passes."
        let rows = HypPick.differences(HypPick.groups([
            c("v2", "okay so push the fix and ping the sink channel once the build passes"),
            c("v3", picked, true),
            c("ultra", "okay so push the fix and ping the sync channel once the bill passes")]))
        #expect(rows.map(\.before) == ["…ping the", "…once the"])
        #expect(rows.map(\.after) == ["channel…", "passes."])
        #expect(rows.map { $0.variants } == [
            [PickVariant(text: "sync", label: "v3, Ultra", picked: true), PickVariant(text: "sink", label: "v2", picked: false)],
            [PickVariant(text: "build", label: "v2, v3", picked: true), PickVariant(text: "bill", label: "Ultra", picked: false)]])
        #expect(rows.compactMap(\.span).map { String(picked[$0]) } == ["sync", "build"])
    }

    @Test func differencesCoverWordsAddedOrLeftOut() {
        func c(_ model: String, _ text: String, _ picked: Bool = false) -> HypCandidate {
            HypCandidate(model: model, transcript: text, picked: picked)
        }
        // Extra words in one hearing, and words missing at the start; case alone is no difference.
        let rows = HypPick.differences(HypPick.groups([c("v2", "Send the file today", true), c("v3", "the File today please")]))
        #expect(rows.map(\.before) == ["", "…file today"])
        #expect(rows.map { $0.variants.map(\.text) } == [["Send", ""], ["", "please"]])
        #expect(rows.map(\.after) == ["the…", ""])
        #expect(rows.map { $0.span == nil } == [false, true])
        #expect(HypPick.differences([]).isEmpty)
    }
}
