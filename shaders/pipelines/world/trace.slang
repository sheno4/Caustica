// Ray dispatch: SBT/cull constants, payload construction, ordinary/reordered radiance, guide probes,
// and shadow visibility. Depends on core.

import world_common;
import world_core;
import bindings;

public static const uint CULL_SECONDARY = 0x01u;
public static const uint CULL_PRIMARY = 0x02u;
public static const uint CULL_VIEW_MODEL = 0x04u;
public static const uint CULL_CAMERA_OWNER = 0x08u;
public static const uint VIEW_MODEL_PRESENT = 64u;
public static const uint VIEW_MODEL_FOREGROUND = 128u;
public static const uint VR_AVATAR_PRESENT = 256u;
// Bit 9: tracked view models (Vivecraft hands and held items) receive the sky diffuse ambient in
// indirect.rgen. Their diffuse GI is enclosed by the owner avatar, so the ambient integrates the sky
// with the owner excluded and replaces the diffuse path's next sky sample.
public static const uint VIEW_MODEL_AMBIENT = 512u;
// Bit 10: the "hand lighting" debug views are active, so the indirect raygen writes gHandDebug and
// pays the extra diagnostic sampling. Off means the debug image is neither cleared nor written.
public static const uint HAND_DEBUG = 1024u;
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
    p.transmissiveHit = 0u;
    return p;
}

// Ordinary radiance trace for latency-sensitive, coherent work such as Pass A. It invokes hit/miss
// shaders directly and therefore requires no invocation-reorder capability.
public void traceRadiance(uint cullMask, float3 ro, float tmin, float3 rd, float tmax,
                    bool showCelestial, float rayConeWidth, float rayConeSpread, bool directView,
                    uint excludedOwnerHeldSlot = 0u) {
    payload = makeRadiancePayload(trackedGeometryFlags(cullMask, directView)
            | payloadHeldSlotFlags(excludedOwnerHeldSlot)
            | (showCelestial ? PAYLOAD_SHOW_CELESTIAL : 0u),
            packHalf2(float2(rayConeWidth, rayConeSpread)));
    TraceRay(topLevelAS, RAY_FLAG_NONE, cullMask,
            SBT_RADIANCE, SBT_STRIDE_BUCKET, MISS_RADIANCE,
            makeRay(ro, tmin, rd, tmax), payload);
}

// Auxiliary RR probes deliberately use ordinary TraceRay. They are one-off, incoherent rays whose
// result is consumed immediately, so paying a reorder barrier and carrying guide state across it only
// adds latency. The dedicated miss record also avoids the atmosphere march: guides need hit-vs-miss,
// not sky radiance.
public void traceGuide(uint cullMask, float3 ro, float tmin, float3 rd, float tmax,
                float rayConeWidth, float rayConeSpread, bool directView = false,
                uint excludedOwnerHeldSlot = 0u) {
    payload = makeRadiancePayload(trackedGeometryFlags(cullMask, directView)
            | payloadHeldSlotFlags(excludedOwnerHeldSlot),
            packHalf2(float2(rayConeWidth, rayConeSpread)));
    TraceRay(topLevelAS, RAY_FLAG_NONE, cullMask, SBT_RADIANCE, SBT_STRIDE_BUCKET,
            MISS_GUIDE, makeRay(ro, tmin, rd, tmax), payload);
}

public uint trackedGeometryMask() {
    return (worldPush.flags & (VIEW_MODEL_PRESENT | VIEW_MODEL_FOREGROUND)) == VIEW_MODEL_PRESENT
            ? CULL_VIEW_MODEL : 0u;
}

public uint trackedGeometryFlags(uint mask, bool directView) {
    if ((mask & CULL_VIEW_MODEL) == 0u) return 0u;
    // The avatar attachment duplicates the physically tracked item when both are in the scene.
    // Controller-rendered arms are only present on the direct camera ray.
    return PAYLOAD_SKIP_OWNER_HELD | (directView ? 0u : PAYLOAD_SKIP_TRACKED_ARM);
}

public uint cameraCullMask() {
    return CULL_PRIMARY | trackedGeometryMask();
}

// The avatar must not shadow the first-person models when shading them.
public uint shadowCullMask(bool viewModelPath) {
    return CULL_SECONDARY | trackedGeometryMask() | (viewModelPath ? 0u : CULL_CAMERA_OWNER);
}

public uint secondaryRadianceCullMask(bool viewModelPath, bool specularView) {
    bool vrAvatar = (worldPush.flags & VR_AVATAR_PRESENT) != 0u;
    // Reflection and transmission see the avatar's own held items and their model transforms.
    // Diffuse transport uses the tracked geometry sampled by the dynamic mesh light estimator.
    uint tracked = vrAvatar && specularView ? 0u : trackedGeometryMask();
    // The owner's body must not shade its own first-person view model in diffuse transport: the sun
    // shadow and the view-model sky ambient already exclude it, and letting diffuse GI hit the body
    // would contradict that occlusion policy. Reflection and transmission keep it. Outside view-model
    // paths the owner stays visible to indirect light and GI on desktop and in VR.
    uint owner = (!viewModelPath || (vrAvatar && specularView)) ? CULL_CAMERA_OWNER : 0u;
    return CULL_SECONDARY | tracked | owner;
}

public bool isTrackedViewModel(bool viewModelHit) {
    return viewModelHit && trackedGeometryMask() != 0u;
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
    // Any-hit pass-throughs set this. A pure white water hit tints by one and leaves the transmittance
    // untouched, so the hit itself has to be reported separately from how much light survived.
    shadowPayload.transmissiveHit = 0u;
    return shadowPayload;
}

public VisibilityResult visibility(uint cullMask, float3 origin, float3 dir, float tmax) {
    // Vulkan requires an identical payload structure for every stage reachable by this trace. The shadow
    // path uses only the albedo view as accumulated transmittance and hitT as the nearest-water crossing.
    Payload shadowPayload = makeShadowPayload();
    shadowPayload.flags |= trackedGeometryFlags(cullMask, false);
    // Shadow SBT records run any-hit only for cutout/translucent/water. Cutout alpha-tests; translucent
    // and water tint that transmittance and pass through. Solid blocks terminate traversal. There is no
    // closest shader worth executing. The lightweight guide miss clears the flags sentinel so this path
    // needs only ordinary TraceRay and no invocation-reorder capability.
    TraceRay(topLevelAS,
            RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH | RAY_FLAG_SKIP_CLOSEST_HIT_SHADER,
            cullMask, SBT_SHADOW, SBT_STRIDE_BUCKET, MISS_GUIDE,
            makeRay(origin, RAY_TMIN, dir, tmax), shadowPayload);
    VisibilityResult result;
    result.transmittance = shadowPayload.flags == 0u
            ? unpackAlbedo(shadowPayload) : float3(0.0, 0.0, 0.0);
    result.waterHitT = shadowPayload.hitT;
    // A transmissive pass-through reports the hit even when its tint left the transmittance at one.
    result.hitAny = shadowPayload.flags != 0u || shadowPayload.transmissiveHit != 0u;
    return result;
}

// `valid` is false when the point projects behind the previous camera, where the perspective divide
// would otherwise manufacture an arbitrarily large NDC. Mirror images reach that case easily: a virtual
// image sits as far behind the reflector as the source is in front, so a reflection seen at a grazing
