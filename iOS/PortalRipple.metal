#include <metal_stdlib>
#include <SwiftUI/SwiftUI.h>
#include "../PortalRefraction.h"
using namespace metal;

static float2 heatCurl(float2 point) {
    const int2 cell = int2(floor(point));
    const float2 t = fract(point);
    const float2 weight = t * t * t * (t * (t * 6.0 - 15.0) + 10.0);
    const float2 slope = 30.0 * t * t * (1.0 - t) * (1.0 - t);
    const float a = portalHeatCell(cell).x;
    const float b = portalHeatCell(cell + int2(1, 0)).x;
    const float c = portalHeatCell(cell + int2(0, 1)).x;
    const float d = portalHeatCell(cell + int2(1, 1)).x;
    // Rotate the gradient of the smooth noise so the displacement can curl around a region.
    return float2(mix(c - a, d - b, weight.x), -mix(b - a, d - c, weight.y)) * slope.yx;
}

static float2 heatHaze(float2 point, float reach, float elapsed, bool bottom) {
    const float2x2 tilt = float2x2(float2(0.94, 0.342), float2(-0.342, 0.94));
    const float2 broad = (point - float2(26.0, -9.0) * elapsed) / float2(65.0, bottom ? 90.0 : 106.0);
    const float2 small = (point - float2(31.0, -12.0) * elapsed) / float2(34.0, 50.0) + float2(2.3, 4.7);
    const float2 broadCurl = tilt * heatCurl(transpose(tilt) * broad) * float2(4.5, 3.9);
    const float2 smallCurl = transpose(tilt) * heatCurl(tilt * small) * float2(1.6, 1.4);
    const float mainReach = reach * 0.69;
    const float start = smoothstep(0.0, mainReach * 0.24, point.x);
    const float main = 1.0 - smoothstep(mainReach * 0.43, mainReach, point.x);
    const float lane = portalHeatFlow(float2((point.y + 9.0 * elapsed) / 133.0, elapsed * 0.24)).x;
    const float carry = smoothstep(0.16, 0.72, lane) * (1.0 - smoothstep(mainReach * 0.94, reach, point.x));
    const float2 curl = broadCurl * (main + 0.48 * (1.0 - main) * carry) + smallCurl * main;
    return start * curl / (1.0 + abs(curl) / float2(19.0, 16.0));
}

static float2 heldBottomBend(float2 point, float2 size, float fromCenter, float strength, float pull) {
    const float reach = size.x * 0.36;
    const float band = smoothstep(0.0, reach * 0.40, point.x)
        * (1.0 - smoothstep(reach * 0.44, reach, point.x));
    // Use one parabola across the whole viewport so the row has no flat crest or shoulders.
    const float across = fromCenter / (size.y * 0.5);
    const float arc = saturate(1.0 - across * across);
    const float bend = 7.0 * band * arc * strength * smoothstep(0.18, 0.65, pull);
    return float2(bend, -0.22 * across * bend);
}

[[ stitchable ]] half4 portalRipple(float2 position, SwiftUI::Layer layer,
                                    float4 bounds, float4 screen, float pull, float strength, float pulsePhase,
                                    float4 prism, float hasTransparentMargin, float bottom, float elapsed) {
    const float2 physicalPoint = position - bounds.xy + screen.xy;
    const float2 point = bottom > 0.5 ? float2(screen.w - physicalPoint.y, physicalPoint.x) : physicalPoint;
    const float2 size = bottom > 0.5 ? screen.wz : screen.zw;
    const float edgeReach = max(1.0, size.x * 0.54);
    const float heatReach = size.x * 0.64;
    if (point.x < 0.0 || point.x > heatReach + 1.0) { return layer.sample(position); }

    const float reach = max(1.0, size.x * mix(0.38, 0.29, pull) * (1.0 + 0.22 * prism.w));
    const float radius = max(1.0, size.y * 0.5 - 1.0);
    const float maximumBend = min(11.0, min(size.x * 0.030, reach * 0.115));
    const float fromCenter = point.y - size.y * 0.5;
    const float retreat = prism.y * smoothstep(0.50, 1.0, prism.x);
    const float settled = smoothstep(0.63, 1.02, prism.z);
    const float stay = 1.0 - smoothstep(0.02, 0.17, retreat);
    const float heatAmount = smoothstep(0.04, 0.25, elapsed) * mix(0.62, 1.0, smoothstep(0.18, 0.63, pull));
    const float sideHold = heatAmount * stay;
    float2 shift = portalEdgeBend(float2(point.x, fromCenter), reach, radius, maximumBend,
                                  pull, strength, pulsePhase, prism.w, bottom > 0.5 ? 1.5 : 1.0 - sideHold);

    // The rainbow moves toward the rim on arrival. Its broad refraction travels inward, then reverses on retreat.
    const float depth = point.x / edgeReach;
    const float center = mix(0.05, 0.86, smoothstep(0.035, 1.0, prism.x)) - 0.62 * retreat;
    const float presence = smoothstep(0.014, 0.34, prism.x)
        * max(1.0 - smoothstep(0.63, 0.93, prism.z), 0.5 * smoothstep(0.025, 0.46, retreat));
    const float packet = 1.0 - smoothstep(0.0, 0.88, abs(depth - center));
    const float pinned = smoothstep(0.0, 0.20, depth) * (1.0 - smoothstep(0.56, 1.0, depth));
    const float bend = maximumBend * 0.90 * strength * presence * packet * pinned * portalArc(fromCenter / radius);
    shift += float2(bend, -0.85 * fromCenter / radius * bend);
    if (bottom > 0.5) {
        // Keep the opening bend until the flow has had time to take over.
        const float arrival = smoothstep(0.0, 0.12, prism.x);
        const float held = smoothstep(0.16, 0.55, elapsed) * mix(1.0, settled, arrival) * stay;
        shift = mix(shift, heldBottomBend(point, size, fromCenter, strength, pull), held);
    } else {
        shift *= mix(1.0, 0.65, sideHold);
    }
    if (heatAmount > 0.0 && point.x < heatReach) {
        shift += heatHaze(point, heatReach, elapsed, bottom > 0.5)
            * heatAmount * strength * portalArc(fromCenter / (radius * 1.16));
    }
    if (all(shift == 0.0)) { return layer.sample(position); }

    const float2 lower = bounds.xy + 0.5;
    const float2 upper = bounds.xy + bounds.zw - 0.5;
    const float2 sampleLimit = float2(26.0, 18.0);
    const float2 sampleShift = shift * float2(-1.0, 1.0);
    const float2 delta = clamp(bottom > 0.5 ? float2(sampleShift.y, -sampleShift.x) : sampleShift,
                               -sampleLimit, sampleLimit);
    // Transparent overscan lets adjacent tiles sample the same screen-space field through their gutter.
    if (hasTransparentMargin > 0.5) { return layer.sample(position + delta); }
    const float2 margin = max(float2(0.0), min(position - lower, upper - position));
    const float2 feather = smoothstep(float2(0.0), max(float2(5.0), abs(delta) * 1.65), margin);
    return layer.sample(clamp(position + delta * feather.x * feather.y, lower, upper));
}
