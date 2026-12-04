// Ray dispatch: SBT/cull constants, payload construction, ordinary/reordered radiance, guide probes,
// and shadow visibility. Depends on core.

import world_common;
import world_core;
import bindings;

public static const uint CULL_SECONDARY = 0x01u;
public static const uint CULL_PRIMARY = 0x02u;
public static const uint CULL_VIEW_MODEL = 0x04u;
public static const uint CULL_CAMERA_OWNER = 0x08u;
public static const uint TLAS_CULL_BITS = 0xffu;
// Traversal policy carried alongside the TLAS instance mask. Only the low byte goes to Vulkan.
public static const uint USE_TRACKED_ARMS = 1u << 8u;
public static const uint VIEW_MODEL_PRESENT = 64u;
public static const uint VIEW_MODEL_FOREGROUND = 128u;
public static const uint VR_AVATAR_PRESENT = 256u;
public static const uint VR_EYE_VIEW = 1024u;
public static const uint TERRAIN_BUCKETS = 4u;
public static const uint SBT_RADIANCE = 0u;
public static const uint SBT_SHADOW = TERRAIN_BUCKETS;
public static const uint SBT_STRIDE_BUCKET = 1u;
public static const uint MISS_RADIANCE = 0u;
public static const uint MISS_GUIDE = 1u;

public RayDesc makeRay(float3 origin, float tmin, float3 dir, float tmax) {
    RayDesc r;
    r.Origin = origin;
    r.TMin = tmin;
    r.Direction = dir;
    r.TMax = tmax;
    return r;
}

public float3 offsetSurfaceOrigin(float3 position, float3 surfaceNormal,
                           float3 outgoingDirection, float bias) {
    float3 sideNormal = dot(surfaceNormal, outgoingDirection) >= 0.0
            ? surfaceNormal : -surfaceNormal;
    return position + sideNormal * bias;
}

// A radiance payload carrying only the two words the invoked hit/miss shader READS: `flags`
// (show-celestial gate, consumed by world.rmiss) and the packed ray cone (consumed by world.rchit for
// texture LOD). Every other member is an OUTPUT that world.rchit/world.rmiss write, so it carries no
// information into a trace and is initialized to a neutral value here.
public Payload makeRadiancePayload(uint flags, uint rayCone) {
    Payload p;
    // Zeroes the packed albedo/normal words directly: both the hit and the miss view read zero out of
    // them (half 0 and float 0 are the same bit pattern), so this is neutral for either case.
    p.surface0 = 0u;
    p.surface1 = 0u;
    p.surface2 = 0u;
    p.hitT = -1.0; // miss sentinel: world.rmiss writes only the surface words, so a miss leaves this negative
    p.motionPrev = half3(0.0h, 0.0h, 0.0h);
    p.f0 = half3(0.0h, 0.0h, 0.0h);
    p.flags = flags;
    p.roughMetal = 0u;
    p.emissionSss = 0u;
    p.iorTransmission = 0u;
    p.rayCone = rayCone;
    return p;
}

// Ordinary radiance trace for latency-sensitive, coherent work such as Pass A. It invokes hit/miss
// shaders directly and therefore requires no invocation-reorder capability.
public void traceRadiance(uint cullMask, float3 ro, float tmin, float3 rd, float tmax,
                    bool showCelestial, float rayConeWidth, float rayConeSpread, bool directView,
                    uint excludedHeldSlots = 0u, bool skipDiffuseSky = false) {
    payload = makeRadiancePayload(trackedGeometryFlags(cullMask, directView)
            | payloadHeldSlotFlags(excludedHeldSlots)
            | (skipDiffuseSky ? PAYLOAD_SKIP_DIFFUSE_SKY : 0u)
            | (showCelestial ? PAYLOAD_SHOW_CELESTIAL : 0u),
            packHalf2(float2(rayConeWidth, rayConeSpread)));
    TraceRay(topLevelAS, RAY_FLAG_NONE, cullMask & TLAS_CULL_BITS,
            SBT_RADIANCE, SBT_STRIDE_BUCKET, MISS_RADIANCE,
            makeRay(ro, tmin, rd, tmax), payload);
}

// Auxiliary RR probes deliberately use ordinary TraceRay. They are one-off, incoherent rays whose
// result is consumed immediately, so paying a reorder barrier and carrying guide state across it only
// adds latency. The dedicated miss record also avoids the atmosphere march: guides need hit-vs-miss,
// not sky radiance.
public Payload traceGuideHit(uint cullMask, float3 ro, float tmin, float3 rd, float tmax,
                float rayConeWidth, float rayConeSpread, bool directView = false,
                uint excludedHeldSlots = 0u) {
    Payload hit = makeRadiancePayload(trackedGeometryFlags(cullMask, directView)
            | payloadHeldSlotFlags(excludedHeldSlots),
            packHalf2(float2(rayConeWidth, rayConeSpread)));
    TraceRay(topLevelAS, RAY_FLAG_NONE, cullMask & TLAS_CULL_BITS, SBT_RADIANCE, SBT_STRIDE_BUCKET,
            MISS_GUIDE, makeRay(ro, tmin, rd, tmax), hit);
    return hit;
}

public void traceGuide(uint cullMask, float3 ro, float tmin, float3 rd, float tmax,
                float rayConeWidth, float rayConeSpread, bool directView = false,
                uint excludedHeldSlots = 0u) {
    payload = traceGuideHit(cullMask, ro, tmin, rd, tmax, rayConeWidth, rayConeSpread,
                            directView, excludedHeldSlots);
}

public uint trackedGeometryMask() {
    return (worldPush.flags & (VIEW_MODEL_PRESENT | VIEW_MODEL_FOREGROUND)) == VIEW_MODEL_PRESENT
            ? CULL_VIEW_MODEL : 0u;
}

public uint trackedGeometryFlags(uint mask, bool directView) {
    if ((mask & CULL_VIEW_MODEL) == 0u) return 0u;
    // The tracked item occupies the light source's actual pose. Skip its avatar attachment when
    // traversing that capture. Arms use the controller pose on camera rays and for hand contacts.
    if ((mask & USE_TRACKED_ARMS) != 0u) return PAYLOAD_SKIP_OWNER_HELD | PAYLOAD_SKIP_AVATAR_ARM;
    return PAYLOAD_SKIP_OWNER_HELD | (directView ? 0u : PAYLOAD_SKIP_TRACKED_ARM);
}

public float3 traceDiffuseSky(uint cullMask, float3 origin, float3 direction) {
    // Use the radiance hit records so cutouts, glass and water agree with the diffuse continuation.
    // Only a miss evaluates the sky. A surface hit leaves the zero-initialized radiance untouched.
    Payload sky = makeRadiancePayload(PAYLOAD_SKY_PROBE | trackedGeometryFlags(cullMask, false), 0u);
    TraceRay(topLevelAS, RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH | RAY_FLAG_SKIP_CLOSEST_HIT_SHADER,
            cullMask & TLAS_CULL_BITS, SBT_RADIANCE, SBT_STRIDE_BUCKET, MISS_RADIANCE,
            makeRay(origin, 0.0, direction, 10000.0), sky);
    return unpackSky(sky);
}

public uint cameraCullMask() {
    return CULL_PRIMARY | trackedGeometryMask();
}

public uint cameraTransmissionCullMask() {
    return CULL_PRIMARY | ((worldPush.flags & VIEW_MODEL_PRESENT) != 0u ? CULL_VIEW_MODEL : 0u);
}

// First-person models receive local contact shadows. World shadow receivers use the full avatar.
public uint shadowCullMask(bool viewModelHit) {
    if (viewModelHit) return CULL_SECONDARY | trackedGeometryMask();
    uint fallback = (worldPush.flags & VR_AVATAR_PRESENT) == 0u ? trackedGeometryMask() : 0u;
    return CULL_SECONDARY | CULL_CAMERA_OWNER | fallback;
}

float handContactWeight(float3 position, float4 boundsMin, float4 boundsMax) {
    if (boundsMin.w == 0.0) return 0.0;
    float3 outside = max(max(boundsMin.xyz - position, position - boundsMax.xyz), float3(0.0));
    // Fade outside the captured geometry by its own dimensions. The bias floor keeps flat meshes
    // and receiver origins displaced for self-intersection from creating a hard boundary.
    float3 fadeDistance = max((boundsMax.xyz - boundsMin.xyz) * 0.5, float3(4.0 * SURF_BIAS));
    if (any(outside >= fadeDistance)) return 0.0;
    float3 distance = outside / fadeDistance;
    return 1.0 - smoothstep(0.0, 1.0, dot(distance, distance));
}

public float trackedContactWeight(float3 position) {
    if ((worldPush.flags & VR_AVATAR_PRESENT) == 0u || trackedGeometryMask() == 0u) return 0.0;
    return max(handContactWeight(position, worldPush.vrContactMin0, worldPush.vrContactMax0),
               handContactWeight(position, worldPush.vrContactMin1, worldPush.vrContactMax1));
}

public uint secondaryRadianceCullMask(bool viewModelPath, bool specularView) {
    bool vrAvatar = (worldPush.flags & VR_AVATAR_PRESENT) != 0u;
    // Reflection and transmission see the avatar's own held items and their model transforms.
    // Diffuse transport uses the tracked geometry sampled by the dynamic mesh light estimator.
    uint tracked = vrAvatar && specularView ? 0u : trackedGeometryMask();
    return CULL_SECONDARY | tracked | (!viewModelPath || vrAvatar ? CULL_CAMERA_OWNER : 0u);
}

public bool isTrackedViewModel(bool viewModelHit) {
    return viewModelHit && trackedGeometryMask() != 0u;
}

public uint crossTrackedDielectric(uint insideSlots, uint heldSlot, bool entering) {
    return entering ? insideSlots | heldSlot : insideSlots & ~heldSlot;
}

// Desktop viewmodels have their own depth layer. The short-circuit still returns the shared material
// payload, including geometry, motion, and optical properties for the subsequent integrator.
public bool traceForegroundViewModel(float3 ro, float3 rd, float2 ndc, float coneWidth, float coneSpread) {
    if ((worldPush.flags & VIEW_MODEL_FOREGROUND) == 0u
            || any(ndc < worldPush.viewModelBounds.xy) || any(ndc > worldPush.viewModelBounds.zw)) {
        return false;
    }
    traceGuide(CULL_VIEW_MODEL, ro, 0.0, rd, 10000.0, coneWidth, coneSpread, true);
    return payload.hitT >= 0.0;
}

public Payload makeShadowPayload() {
    Payload shadowPayload;
    shadowPayload.surface0 = 0u;
    shadowPayload.surface1 = 0u;
    shadowPayload.surface2 = 0u;
    // The albedo view is this ray's accumulated transmittance; the any-hits multiply into it.
    packAlbedo(shadowPayload, float3(1.0, 1.0, 1.0));
    shadowPayload.hitT = -1.0; // water-crossing sentinel, filled by the water any-hit
    shadowPayload.motionPrev = half3(0.0h, 0.0h, 0.0h);
    shadowPayload.f0 = half3(0.0h, 0.0h, 0.0h);
    // world_guide.rmiss clears this sentinel. An accepted opaque hit skips closest-hit and therefore
    // leaves it set, while ignored translucent/water hits continue until either a later opaque hit or miss.
    shadowPayload.flags = 1u;
    shadowPayload.roughMetal = 0u;
    shadowPayload.emissionSss = 0u;
    shadowPayload.iorTransmission = 0u;
    shadowPayload.rayCone = 0u;
    return shadowPayload;
}

VisibilityResult traceVisibility(uint cullMask, float3 origin, float3 dir, float tmax) {
    // Vulkan requires an identical payload structure for every stage reachable by this trace. The shadow
    // path uses albedo for transmittance, hitT for the nearest water crossing and iorTransmission for its side.
    Payload shadowPayload = makeShadowPayload();
    shadowPayload.flags |= trackedGeometryFlags(cullMask, false);
    // Shadow SBT records run any-hit only for cutout/translucent/water. Cutout alpha-tests; translucent
    // and water tint that transmittance and pass through. Solid blocks terminate traversal. There is no
    // closest shader worth executing. The lightweight guide miss clears the flags sentinel so this path
    // needs only ordinary TraceRay and no invocation-reorder capability.
    TraceRay(topLevelAS,
            RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH | RAY_FLAG_SKIP_CLOSEST_HIT_SHADER,
            cullMask & TLAS_CULL_BITS, SBT_SHADOW, SBT_STRIDE_BUCKET, MISS_GUIDE,
            makeRay(origin, RAY_TMIN, dir, tmax), shadowPayload);
    VisibilityResult result;
    result.transmittance = shadowPayload.flags == 0u
            ? unpackAlbedo(shadowPayload) : float3(0.0, 0.0, 0.0);
    result.waterExitT = shadowPayload.iorTransmission != 0u ? shadowPayload.hitT : -1.0;
    return result;
}

public VisibilityResult visibility(uint cullMask, float3 origin, float3 dir, float tmax) {
    // The avatar remains the world shadow caster beyond each tracked hand's contact region.
    if ((cullMask & CULL_CAMERA_OWNER) == 0u) return traceVisibility(cullMask, origin, dir, tmax);
    float contact = trackedContactWeight(origin);
    if (contact <= 0.0) return traceVisibility(cullMask, origin, dir, tmax);

    uint contactMask = cullMask | trackedGeometryMask() | USE_TRACKED_ARMS;
    VisibilityResult tracked = traceVisibility(contactMask, origin, dir, tmax);
    if (contact >= 1.0) return tracked;

    VisibilityResult avatar = traceVisibility(cullMask, origin, dir, tmax);
    VisibilityResult result;
    result.transmittance = lerp(avatar.transmittance, tracked.transmittance, contact);
    result.waterExitT = any(avatar.transmittance > 0.0) ? avatar.waterExitT : tracked.waterExitT;
    return result;
}

// `valid` is false when the point projects behind the previous camera, where the perspective divide
// would otherwise manufacture an arbitrarily large NDC. Mirror images reach that case easily: a virtual
// image sits as far behind the reflector as the source is in front, so a reflection seen at a grazing
