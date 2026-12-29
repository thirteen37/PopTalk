    public func labLogProbs(_ samples: [Float]) async throws -> ([[Float]], Int) {
        let spotter = CtcKeywordSpotter(models: ctcModels)
        return (try await spotter.spotKeywordsWithLogProbs(audioSamples: samples, customVocabulary: CustomVocabularyContext(terms: [])).logProbs, spotter.blankId)
    }

