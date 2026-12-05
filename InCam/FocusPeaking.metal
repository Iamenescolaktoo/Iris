#include <metal_stdlib>

using namespace metal;

// Matches MetalPetal's passthrough vertex output. The fragment below is
// paired with its built-in vertex function by MTIRenderPipelineKernel.
struct FocusPeakingVertexOut {
    float4 position [[position]];
    float2 textureCoordinate;
};

inline float focusPeakingLuma(float3 rgb) {
    return dot(rgb, float3(0.2126, 0.7152, 0.0722));
}

/// A compact high-frequency focus-peaking fragment. It rejects ordinary broad
/// object boundaries (which remain strong even when defocused) and only marks
/// tightly resolved local detail. This is intentionally an overlay, not a
/// re-render of the camera image below it.
fragment float4 focusPeakingOverlay(
    FocusPeakingVertexOut vertexIn [[stage_in]],
    texture2d<float, access::sample> sourceTexture [[texture(0)]],
    sampler sourceSampler [[sampler(0)]]) {
    const float2 texel = 1.0 / float2(sourceTexture.get_width(), sourceTexture.get_height());
    const float2 uv = vertexIn.textureCoordinate;

    const float topLeft = focusPeakingLuma(sourceTexture.sample(sourceSampler, uv + texel * float2(-1, -1)).rgb);
    const float top = focusPeakingLuma(sourceTexture.sample(sourceSampler, uv + texel * float2(0, -1)).rgb);
    const float topRight = focusPeakingLuma(sourceTexture.sample(sourceSampler, uv + texel * float2(1, -1)).rgb);
    const float left = focusPeakingLuma(sourceTexture.sample(sourceSampler, uv + texel * float2(-1, 0)).rgb);
    const float right = focusPeakingLuma(sourceTexture.sample(sourceSampler, uv + texel * float2(1, 0)).rgb);
    const float bottomLeft = focusPeakingLuma(sourceTexture.sample(sourceSampler, uv + texel * float2(-1, 1)).rgb);
    const float bottom = focusPeakingLuma(sourceTexture.sample(sourceSampler, uv + texel * float2(0, 1)).rgb);
    const float bottomRight = focusPeakingLuma(sourceTexture.sample(sourceSampler, uv + texel * float2(1, 1)).rgb);
    const float center = focusPeakingLuma(sourceTexture.sample(sourceSampler, uv).rgb);

    const float horizontal = -topLeft - 2.0 * left - bottomLeft + topRight + 2.0 * right + bottomRight;
    const float vertical = -topLeft - 2.0 * top - topRight + bottomLeft + 2.0 * bottom + bottomRight;
    const float edgeContrast = length(float2(horizontal, vertical));

    // A defocused large edge can still pass a Sobel threshold. The discrete
    // Laplacian measures local high-frequency detail instead: it rises for
    // crisp one/few-pixel texture and falls away as that texture blurs. Using
    // the four cardinal samples also rejects isolated sensor-noise speckles.
    const float microDetail = abs(4.0 * center - left - right - top - bottom);
    const float diagonalDetail = abs(4.0 * center - topLeft - topRight - bottomLeft - bottomRight);
    const float resolvedDetail = max(microDetail, diagonalDetail * 0.5);

    // Peaking must be decisive: broad, soft contrast and isolated red dots
    // remain fully transparent. These gates are intentionally conservative;
    // a future user sensitivity control can lower them without changing the
    // core "no fuzzy edge" behavior.
    const bool isResolved = edgeContrast >= 0.72 && resolvedDetail >= 0.24;
    const float opacity = isResolved ? 0.82 : 0.0;
    return float4(1.0, 0.015, 0.0, opacity);
}
