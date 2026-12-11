// NVIDIA Image Scaling configuration, ported from NVScalerUpdateConfig in NIS_Config.h
// (NVIDIA Image Scaling SDK v1.0.3, MIT licence, (c) 2022 NVIDIA CORPORATION & AFFILIATES).
// SDR only. Memory layout must match `struct NISConfig` in NISShader.swift.

struct NISConfig {
    var kDetectRatio: Float = 0
    var kDetectThres: Float = 0
    var kMinContrastRatio: Float = 0
    var kRatioNorm: Float = 0
    var kContrastBoost: Float = 0
    var kEps: Float = 0
    var kSharpStartY: Float = 0
    var kSharpScaleY: Float = 0
    var kSharpStrengthMin: Float = 0
    var kSharpStrengthScale: Float = 0
    var kSharpLimitMin: Float = 0
    var kSharpLimitScale: Float = 0
    var kScaleX: Float = 0
    var kScaleY: Float = 0
    var kDstNormX: Float = 0
    var kDstNormY: Float = 0
    var kSrcNormX: Float = 0
    var kSrcNormY: Float = 0
    var kInputViewportOriginX: UInt32 = 0
    var kInputViewportOriginY: UInt32 = 0
    var kInputViewportWidth: UInt32 = 0
    var kInputViewportHeight: UInt32 = 0
    var kOutputViewportOriginX: UInt32 = 0
    var kOutputViewportOriginY: UInt32 = 0
    var kOutputViewportWidth: UInt32 = 0
    var kOutputViewportHeight: UInt32 = 0
    var reserved0: Float = 0
    var reserved1: Float = 0

    // Must match the defines in the kernel.
    static let blockWidth = 32
    static let blockHeight = 24
    static let threadGroupSize = 256

    /// sharpness 0…1. Returns nil when the scale is outside what NIS supports (1x…2x upscale).
    static func scaler(sharpness: Float, inputWidth: Int, inputHeight: Int,
                       outputWidth: Int, outputHeight: Int) -> NISConfig? {
        guard inputWidth > 0, inputHeight > 0, outputWidth > 0, outputHeight > 0 else { return nil }
        let clamped = max(min(1, sharpness), 0)
        let sharpenSlider = clamped - 0.5   // 0…1 → -0.5…+0.5

        // Different ranges for 0–50% and 50–100%: 0% means no sharpening, 100% isn't too much.
        let maxScale: Float = sharpenSlider >= 0 ? 1.25 : 1.75
        let minScale: Float = sharpenSlider >= 0 ? 1.25 : 1.0
        let limitScale: Float = sharpenSlider >= 0 ? 1.25 : 1.0

        let kDetectRatio: Float = 2 * 1127 / 1024
        // SDR parameters
        let kDetectThres: Float = 64 / 1024
        let kMinContrastRatio: Float = 2
        let kMaxContrastRatio: Float = 10
        let kSharpStartY: Float = 0.45
        let kSharpEndY: Float = 0.9
        let kSharpStrengthMin = max(0, 0.4 + sharpenSlider * minScale * 1.2)
        let kSharpStrengthMax = 1.6 + sharpenSlider * maxScale * 1.8
        let kSharpLimitMin = max(0.1, 0.14 + sharpenSlider * limitScale * 0.32)
        let kSharpLimitMax = 0.5 + sharpenSlider * limitScale * 0.6

        var c = NISConfig()
        c.kInputViewportWidth = UInt32(inputWidth)
        c.kInputViewportHeight = UInt32(inputHeight)
        c.kOutputViewportWidth = UInt32(outputWidth)
        c.kOutputViewportHeight = UInt32(outputHeight)
        c.kSrcNormX = 1 / Float(inputWidth)
        c.kSrcNormY = 1 / Float(inputHeight)
        c.kDstNormX = 1 / Float(outputWidth)
        c.kDstNormY = 1 / Float(outputHeight)
        c.kScaleX = Float(inputWidth) / Float(outputWidth)
        c.kScaleY = Float(inputHeight) / Float(outputHeight)
        c.kDetectRatio = kDetectRatio
        c.kDetectThres = kDetectThres
        c.kMinContrastRatio = kMinContrastRatio
        c.kRatioNorm = 1 / (kMaxContrastRatio - kMinContrastRatio)
        c.kContrastBoost = 1
        c.kEps = 1 / 255
        c.kSharpStartY = kSharpStartY
        c.kSharpScaleY = 1 / (kSharpEndY - kSharpStartY)
        c.kSharpStrengthMin = kSharpStrengthMin
        c.kSharpStrengthScale = kSharpStrengthMax - kSharpStrengthMin
        c.kSharpLimitMin = kSharpLimitMin
        c.kSharpLimitScale = kSharpLimitMax - kSharpLimitMin

        if c.kScaleX < 0.5 || c.kScaleX > 1 || c.kScaleY < 0.5 || c.kScaleY > 1 { return nil }
        return c
    }
}
