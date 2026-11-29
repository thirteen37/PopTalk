// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Poptalk",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.3", traits: []),
        .package(url: "https://github.com/ml-explore/mlx-swift-lm.git", exact: "3.33.0"),
        // mlx-swift-lm 3.x ships no tokenizer or downloader; these are its documented integration (MLXHuggingFace macros).
        .package(url: "https://github.com/huggingface/swift-transformers.git", exact: "1.4.0"),
        .package(url: "https://github.com/huggingface/swift-huggingface.git", exact: "1.0.1"),
    ],
    targets: [
        .target(name: "PoptalkCore"),
        // Speech recognition (FluidAudio), shared by the app and the benchmark; keeps PoptalkCore dependency-free.
        .target(name: "PoptalkSpeech", dependencies: ["PoptalkCore", .product(name: "FluidAudio", package: "FluidAudio")]),
        // In-process MLX inference (the `mlx` provider), shared by the app and the benchmark.
        .target(name: "PoptalkMLX", dependencies: [
            "PoptalkCore",
            .product(name: "MLXLLM", package: "mlx-swift-lm"),
            .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
            .product(name: "MLXHuggingFace", package: "mlx-swift-lm"),
            .product(name: "HuggingFace", package: "swift-huggingface"),
            .product(name: "Tokenizers", package: "swift-transformers"),
        ]),
        .executableTarget(
            name: "Poptalk",
            dependencies: ["PoptalkCore", "PoptalkSpeech", "PoptalkMLX", .product(name: "FluidAudio", package: "FluidAudio")]
        ),
        .executableTarget(name: "PoptalkBench", dependencies: ["PoptalkCore", "PoptalkSpeech", "PoptalkMLX"]),
        // Fine-tuning data (#21): batch transcription, production prompt rendering, teacher completions.
        .executableTarget(name: "PoptalkDatagen", dependencies: ["PoptalkCore", "PoptalkSpeech", "PoptalkMLX"]),
        // decider_golden.jsonl: a copy of training/'s, the Python request contract (#75); PoptalkMLXTests reads it too.
        .testTarget(name: "PoptalkCoreTests", dependencies: ["PoptalkCore"], resources: [.copy("Resources/decider_golden.jsonl")]),
        // Checks against the real model files; each test skips when they aren't downloaded.
        // Fixtures: the committed zero-shot decider heads, read by path (training/decider_golden_scores.jsonl names them).
        .testTarget(name: "PoptalkMLXTests", dependencies: ["PoptalkMLX"], exclude: ["Fixtures"]),
    ]
)
