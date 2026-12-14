fragment half4 desktopRippleFragment(FragmentInput in [[stage_in]], constant float4 &frame [[buffer(0)]],
                                      constant float4 &contentBounds [[buffer(1)]],
                                      constant float2 &pulse [[buffer(2)]],
                                      texture2d<half> desktop [[texture(0)]]) {
    constexpr sampler background(coord::normalized, address::clamp_to_edge, filter::linear);
    const float2 location = mix(contentBounds.xy, contentBounds.zw, in.uv);

    const float width = frame.x * (contentBounds.z - contentBounds.x);
    const float fromRight = (contentBounds.z - location.x) * frame.x;
    const float fromCenter = (location.y - 0.5) * frame.y;
    const float side = location.y < 0.5 ? 0.5 - contentBounds.y : contentBounds.w - 0.5;

    // The feathered seam samples the desktop at its original coordinates.
    const float featherX = min(28.0, width * 0.10);
    const float featherY = clamp(side * frame.y * 0.12, 1.0, 24.0);
    const float furthestWarp = min(width - featherX, 1.0 + frame.x * 0.26);
    const float coverageX = 1.0 - smoothstep(furthestWarp, furthestWarp + featherX, fromRight);
    const float coverageY = smoothstep(0.0, featherY, side * frame.y - abs(fromCenter));
    const float opacity = min(coverageX, coverageY);
    if (opacity <= 0.0) { return half4(0.0h); }

    float2 shift = 0.0;
    if (opacity >= 1.0 && frame.w > 0.0) {
        const float span = frame.x * mix(0.26, 0.18, frame.z) * (1.0 + 0.22 * pulse.y);
        const float reach = max(1.0, min(furthestWarp - 1.0, span));
        const float radius = max(1.0, side * frame.y - featherY - 1.0);
        const float maximumBend = min(min(frame.x * 0.023, reach * 0.125), radius * 0.22);
        shift = portalEdgeBend(float2(fromRight, fromCenter), reach, radius, maximumBend,
                              frame.z, frame.w, pulse.x, pulse.y);
    }
    const float2 samplePoint = location + shift / frame.xy;
    const half alpha = half(opacity);
    return half4(desktop.sample(background, samplePoint).rgb * alpha, alpha);
}
