// DLSS-RR guide state and everything that resolves it: the gv_* captures, the foreground specular
// surface and its reflection motion vector, and the image writes.
// PRIMARY PASS ONLY. Depends on trace, water and segment.

// Primary-visibility guide attributes. Pass A traces exactly one sample per pixel; a split reflection
// leaf supplies the spec endpoint and its transmission leaf may replace the ordinary tuple.

import world_common;
import world_core;
import bindings;
import math;
import medium;
import water;
import trace;

public static float3 gv_normal = float3(0.0, 0.0, 0.0);
public static float3 gv_albedo = float3(0.0, 0.0, 0.0);
// The diffuse-albedo guide's alpha lane is not consumed by DLSS-RR. Preserve whether the visible
// guide endpoint emits so downstream exposure metering can cap large lava/glowstone populations
// without another material-ID image.
public static bool gv_emissive = false;
public static float gv_rough = 0.0;
public static float3 gv_hitCamRel = float3(0.0, 0.0, 0.0);       // primary-surface hit position relative to the current camera
public static bool gv_motionUseRefracted = false; // true when the MV tracks the refracted hit (its own reprojection delta)
// World-space displacement of the motion-guide surface since the previous frame (0 for static
// terrain/sky, an entity's per-vertex/object motion for a dynamic hit).
public static float3 gv_motionObjDisp = float3(0.0, 0.0, 0.0);
// Transmission replaces the ordinary guide tuple with the visible destination, so RR's specular inputs
// (specular albedo + reflection MV) need the foreground glass/water interface kept separately. This is
// the surface the reflection physically lives on; for an opaque primary hit it is that hit itself.
public struct SpecSurface {
    public float3 camRel;         // interface position relative to the current camera
    public float3 normal;         // FP32: reflection reprojection amplifies normal quantization at distance
    public float3 previousNormal; // the same normal one frame ago; equal to `normal` unless the surface animates
    public float3 biasNormal;     // geometric normal, used only to offset a ray origin off the surface
    public float3 motionPrev;     // current-minus-previous displacement of the reflecting surface
    public float roughness;
    public float3 albedo;         // specular albedo fed to DLSS-RR for demodulation (0 = pure diffuse)
    public bool viewModel;
    public uint excludedHeldSlots;
    public bool insideHeldGlass;
    public bool transmittedWater;
    public float3 transmittedIncident;
};
public static SpecSurface gv_spec = {};

// Static surfaces reuse one normal for all three roles. Water overrides them (wave-displaced shading
// normal now and last frame, flat geometric normal for the bias) via the six-argument form.
public SpecSurface makeSpecSurface(float3 camRel, float3 normal, float3 previousNormal,
                            float3 biasNormal, float3 motionPrev, float roughness, float3 albedo) {
    SpecSurface s;
    s.camRel = camRel;
    s.normal = normal;
    s.previousNormal = previousNormal;
    s.biasNormal = biasNormal;
    s.motionPrev = motionPrev;
    s.roughness = roughness;
    s.albedo = albedo;
    s.viewModel = false;
    s.excludedHeldSlots = 0u;
    s.insideHeldGlass = false;
    s.transmittedWater = false;
    s.transmittedIncident = float3(0.0);
    return s;
}

public SpecSurface makeSpecSurface(float3 camRel, float3 normal, float roughness, float3 albedo) {
    return makeSpecSurface(camRel, normal, normal, normal,
            float3(0.0, 0.0, 0.0), roughness, albedo);
}

public SpecSurface makeSpecSurface(float3 camRel, float3 normal, float3 motionPrev,
                            float roughness, float3 albedo) {
    return makeSpecSurface(camRel, normal, normal, normal, motionPrev, roughness, albedo);
}
// Points without a previous projection have no history at the current pixel. Use a finite motion
// vector that sends the history lookup outside the previous viewport.
float2 invalidHistoryMotion(float2 size) {
    return float2(-min(1.5 * size.x, HALF_MAX), 0.0);
}

float2 historyMotion(float4 previousClip, float2 currentNdc, float2 size) {
    if (previousClip.w <= 0.0 || !all(isfinite(previousClip.xyw))) {
        return invalidHistoryMotion(size);
    }
    float2 deltaNdc = previousClip.xy / previousClip.w - currentNdc;
    if (!all(isfinite(deltaNdc))) {
        return invalidHistoryMotion(size);
    }
    // Valid on-screen motion spans at most two NDC units. Limit extreme projections near the
    // previous eye plane while keeping their history lookup well outside the viewport.
    float2 motion = clamp(deltaNdc, float2(-3.0), float2(3.0)) * (0.5 * size);
    return clamp(motion, float2(-HALF_MAX), float2(HALF_MAX));
}

float3 mirrorPosition(float3 point, float3 planePoint, float3 normal) {
    return point - 2.0 * normal * dot(point - planePoint, normal);
}

// A feature seen through glass arrives along the original eye ray at approximately this depth.
// Keeping that ray direction gives stable reprojection under rotation. Depth approximates parallax.
float3 apparentCameraPosition(float3 worldPosition, float3 eyeDirection) {
    float3 cameraRelative = worldPosition - worldPush.camOffset;
    return eyeDirection * max(dot(cameraRelative, eyeDirection), RAY_TMIN);
}

// Project the reflected object's virtual image without a ray-plane division at grazing angles.
float4 previousReflectionClip(float3 surfacePos, float3 surfaceNormal, float3 surfaceMotionPrev,
                             float3 reflectedWorldPos, float3 reflectedMotionPrev, float3 opticalOffset) {
    float3 n = normalize(surfaceNormal); // mirror(P) is orientation-independent, so no viewer flip needed
    float3 previousSurfacePos = surfacePos - surfaceMotionPrev;
    float3 prevHit = reflectedWorldPos - reflectedMotionPrev;
    float3 mirroredHit = mirrorPosition(prevHit, previousSurfacePos, n);
    return mul(worldPush.prevViewProj,
               float4(mirroredHit - worldPush.camOffset + worldPush.camDelta + opticalOffset, 1.0));
}

// Reflection guides remain owned by the physical foreground interface even when transmission later
// replaces the ordinary guide tuple. The same non-SER probe resolves both motion and, for exact
// mirrors, the reflected terminal's diffuse content. Destinations without a stable diffuse albedo keep
// the foreground material reflectance: sky, emissive surfaces, metals, and another dielectric/mirror
// would otherwise give RR a zero or recursively defined demodulation signal.
public float2 resolveSpecularGuides(SpecSurface surface, float3 primaryDir,
                             float2 currentNdc, float2 size, float primaryConeSpread,
                             bool primaryVrWater, out float3 specAlbedo) {
    specAlbedo = surface.albedo;
    if (length(surface.normal) < 0.5
            || max(surface.albedo.r, max(surface.albedo.g, surface.albedo.b)) <= 0.001
            || surface.roughness > SPEC_MOTION_ALPHA_MAX) {
        return float2(0.0, 0.0);
    }

    float3 surfacePos = surface.camRel + worldPush.camOffset;
    float3 n = normalize(surface.normal);
    float3 incident = surface.transmittedWater ? surface.transmittedIncident : primaryDir;
    bool stereoWater = primaryVrWater || surface.transmittedWater;
    float3 specDir = reflect(incident, n);

    // Pass A stops radiance traversal at the first split, so reflection motion keeps one dedicated,
    // deterministic guide probe.
    uint reflectionMask = surface.insideHeldGlass ? cameraTransmissionCullMask()
            : secondaryRadianceCullMask(surface.viewModel, true);
    float3 specOrigin = offsetSurfaceOrigin(surfacePos, surface.biasNormal, specDir, SURF_BIAS);
    traceGuide(reflectionMask, specOrigin,
            RAY_TMIN, specDir, 10000.0,
            max(length(surface.camRel) * primaryConeSpread, RAY_CONE_MIN_WIDTH),
            max(primaryConeSpread, RAY_CONE_MIN_SPREAD), surface.insideHeldGlass,
            surface.insideHeldGlass ? 0u : surface.excludedHeldSlots);
    float3 reflectedHit;
    float3 reflectedMotionPrev;
    if (payload.hitT > 0.0) {
        reflectedHit = (surface.transmittedWater ? specOrigin : surfacePos) + specDir * payload.hitT;
        uint reflectedMaterial = payloadMaterial();
        // Closest-hit writes motionPrev for every material. Terrain/water are zero; dynamic opaque and
        // dielectric entities carry their per-vertex/object displacement.
        reflectedMotionPrev = payload.motionPrev;
        if (surface.roughness <= MIRROR_ALPHA_MAX
                && (reflectedMaterial == MATERIAL_OPAQUE
                    || reflectedMaterial == MATERIAL_PARTICLE)
                && payloadEmission() <= 0.0) {
            float3 reflectedAlbedo = payloadAlbedo();
            float3 reflectedDiffuse = reflectedMaterial == MATERIAL_PARTICLE
                    ? reflectedAlbedo
                    : reflectedAlbedo * (1.0 - clamp(payloadMetalness(), 0.0, 1.0));
            if (max(reflectedDiffuse.r, max(reflectedDiffuse.g, reflectedDiffuse.b)) > 0.001) {
                specAlbedo = surface.albedo * reflectedDiffuse;
            }
        }
    } else {
        if (stereoWater) {
            // Infinite reflected sky has rotation but no translational parallax.
            float4 previousClip = mul(worldPush.prevViewProj, float4(primaryDir, 0.0));
            return historyMotion(previousClip, currentNdc, size);
        }
        reflectedHit = surfacePos + specDir * 1.0e6;
        reflectedMotionPrev = float3(0.0, 0.0, 0.0);
    }
    // A wave tangent is valid locally at this hit. Reuse it to estimate camera parallax in VR;
    // rotating the whole virtual image by its phase delta makes distant reflections slide.
    float3 previousN = !stereoWater && length(surface.previousNormal) >= 0.5
            ? normalize(surface.previousNormal) : n;
    float3 opticalOffset = float3(0.0);
    if (surface.transmittedWater) {
        float3 mirroredHit = mirrorPosition(reflectedHit, surfacePos, n);
        opticalOffset = apparentCameraPosition(mirroredHit, primaryDir) - (mirroredHit - worldPush.camOffset);
    }
    float4 previousClip = previousReflectionClip(
            surfacePos, previousN, surface.motionPrev,
            reflectedHit, reflectedMotionPrev, opticalOffset);
    return historyMotion(previousClip, currentNdc, size);
}

public void setTransmissionGuide(float3 hitCamRel, float3 motionPrev, float3 normal,
                          float roughness, float3 diffuseAlbedo, bool emissive) {
    gv_hitCamRel = hitCamRel;
    gv_motionObjDisp = motionPrev;
    gv_motionUseRefracted = true;
    gv_normal = normal;
    gv_rough = roughness;
    gv_albedo = diffuseAlbedo;
    gv_emissive = emissive;
}

// Deterministic ordinary guide behind the first transmitted interface. This is guide-only work:
// radiance reflection/transmission continuations are queued at the first split and traced by Pass B.
public void resolveTransmissionGuide(float3 surfacePos, float3 primaryDir, float3 transmittedDir,
                              float3 surfaceBiasNormal, MediumStack medium, float rayBias,
                              float rayConeWidth, float rayConeSpread, float3 guideFilter,
                              bool viewModelPath, bool cameraTransmission) {
    if (dot(transmittedDir, transmittedDir) <= 0.0) return;

    float3 direction = normalize(transmittedDir);
    float3 ro = offsetSurfaceOrigin(surfacePos, surfaceBiasNormal, direction, rayBias);
    bool vrScene = trackedGeometryMask() != 0u || (worldPush.flags & VR_AVATAR_PRESENT) != 0u;
    bool stereoEye = (worldPush.flags & VR_EYE_VIEW) != 0u;

    // The camera interface consumed bounce 0; the remaining configured bounce budget is the natural
    // cap for deterministic guide crossings too.
    for (uint crossing = 0u; crossing < worldPush.maxBounces; ++crossing) {
        uint mask = cameraTransmission ? cameraTransmissionCullMask()
                : (vrScene ? secondaryRadianceCullMask(viewModelPath, true) : cameraCullMask());
        traceGuide(mask, ro, cameraTransmission ? 0.0 : RAY_TMIN, direction, 10000.0,
                rayConeWidth, rayConeSpread, cameraTransmission);
        if (payload.hitT <= 0.0) {
            setTransmissionGuide((ro + direction * 1.0e6) - worldPush.camOffset,
                    float3(0.0, 0.0, 0.0), float3(0.0, 0.0, 0.0), 1.0,
                    guideFilter * SKY_DIFF_ALBEDO, false);
            return;
        }

        if (cameraTransmission) guideFilter *= exp(-medium.current.extinction * payload.hitT);
        rayConeWidth = max(rayConeWidth + rayConeSpread * payload.hitT, RAY_CONE_MIN_WIDTH);
        uint material = payloadMaterial();
        float3 interfacePos = ro + direction * payload.hitT;
        if (material == MATERIAL_OPAQUE || material == MATERIAL_PARTICLE) {
            float endpointRoughness = material == MATERIAL_PARTICLE
                    ? 1.0 : clamp(payloadRoughness(), 0.0, 1.0);
            float3 hitAlbedo = payloadAlbedo();
            float3 endpointAlbedo = material == MATERIAL_PARTICLE
                    ? hitAlbedo
                    : hitAlbedo * (1.0 - clamp(payloadMetalness(), 0.0, 1.0));
            setTransmissionGuide(interfacePos - worldPush.camOffset, payload.motionPrev,
                    payloadNormal(), endpointRoughness, guideFilter * endpointAlbedo,
                    payloadEmission() > 0.0);
            return;
        }
        if (material != MATERIAL_WATER && material != MATERIAL_DIELECTRIC) return;
        viewModelPath = viewModelPath || payloadViewModel();

        bool isWater = material == MATERIAL_WATER;
        bool heldFilter = payloadHeldDielectric();
        bool entering = payloadDielectricEntering();
        bool viewModelInterface = payloadViewModel();
        float3 geometricNormal = normalize(payloadNormal());
        float3 interfaceNormal = geometricNormal;
        if (isWater && (worldPush.flags & 16u) != 0u) {
            float waterFootprint = rayConeWidth
                    / max(abs(dot(-direction, geometricNormal)), 0.2);
            interfaceNormal = applyWaterWaves(geometricNormal,
                    interfacePos.xz + worldPush.waterAnchor.xy,
                    worldPush.waterParams.w, waterFootprint);
        }

        float transmission = clamp(payloadTransmission(), 0.0, 1.0);
        Medium entered = makeDielectricMedium(isWater, max(payloadIor(), 1.0),
                                               payloadAlbedo(), transmission, heldFilter);
        float etaT = entering ? entered.ior : medium.outer.ior;
        if (stereoEye && isWater) {
            // RR follows the same water layer when seen through glass as when seen directly.
            float3 surfaceMotion = payload.motionPrev;
            float fresnel = fresnelDielectric(saturate(dot(-direction, interfaceNormal)), medium.current.ior, etaT);
            setTransmissionGuide(apparentCameraPosition(interfacePos, primaryDir), surfaceMotion,
                                 interfaceNormal, 0.0, float3(0.0), false);
            gv_spec = makeSpecSurface(interfacePos - worldPush.camOffset, interfaceNormal, interfaceNormal,
                                      geometricNormal, surfaceMotion, 0.0, guideFilter * fresnel);
            gv_spec.viewModel = viewModelInterface;
            gv_spec.transmittedWater = true;
            gv_spec.transmittedIncident = direction;
            return;
        }
        float3 nextDirection = refract(direction, interfaceNormal, medium.current.ior / etaT);
        if (dot(nextDirection, nextDirection) <= 0.0) {
            // Never let a TIR reflection become ordinary diffuse/depth.
            setTransmissionGuide(interfacePos - worldPush.camOffset,
                    isWater ? float3(0.0, 0.0, 0.0) : float3(payload.motionPrev),
                    interfaceNormal, 0.0, float3(0.0, 0.0, 0.0), false);
            return;
        }
        if (entering) {
            if (heldFilter) {
                guideFilter *= dielectricTransmittance(payloadAlbedo(), transmission);
            } else if (!cameraTransmission && !isWater) {
                guideFilter *= payloadAlbedo();
            }
            mediumPush(medium, entered);
        } else {
            mediumPop(medium);
        }
        direction = normalize(nextDirection);
        ro = offsetSurfaceOrigin(interfacePos, geometricNormal, direction,
                isWater ? SURF_BIAS : INSET_TRANSMIT_BIAS);
    }
}

// Resolve the captured gv_* guide state into the DLSS-RR guide images after Pass A queues continuations.
public void writeGuides(int2 pix, float3 primaryDir, float2 jndc, float2 size,
                        float primaryConeSpread, bool primaryVrWater) {
    // Reflection remains owned by the foreground interface even when a dielectric replaced the ordinary
    // tuple with the transmitted destination.
    float3 specAlbedo;
    float2 specMotion = resolveSpecularGuides(
            gv_spec, primaryDir, jndc, size, primaryConeSpread, primaryVrWater, specAlbedo);

    // Hardware (non-linear, reversed-Z) depth for DLSS-RR + Frame Generation: project the camera-relative
    // primary hit through the forward view-projection and take ndc z/w — exactly the value a rasterizer
    // would write. Reversed-Z (near=1, far=0), so DLSS gets the DepthInverted flag; sky's far hit -> ~0.
    // Clear transmission uses destination depth so the entire ordinary tuple describes one layer.
    float4 curClip = mul(worldPush.curViewProj, float4(gv_hitCamRel, 1.0));
    float depth = curClip.w > 0.0 ? curClip.z / curClip.w : 0.0;

    // Motion vector: reproject this guide point through the previous frame's view-projection.
    // The primary ray was cast through the JITTERED ndc (jndc), so this hit's current screen position is
    // jndc, NOT the pixel centre. Subtract jndc so the MV is jitter-free (= 0 when static), which is
    // what DLSS expects with MVJittered unset. Scaled from NDC into render-pixel space.
    // For a dynamic surface, previous-frame position is the current point minus its world-space
    // displacement; subtracting gv_motionObjDisp de-cameras the MV.
    float4 prevClip = mul(worldPush.prevViewProj,
            float4(gv_hitCamRel + worldPush.camDelta - gv_motionObjDisp, 1.0));
    // Transmitted content is its own feature: compare its previous and current projections rather than
    // subtracting the primary interface's jittered NDC.
    float2 motion;
    if (!gv_motionUseRefracted) {
        motion = historyMotion(prevClip, jndc, size);
    } else if (curClip.w > 0.0 && all(isfinite(curClip.xyw))) {
        motion = historyMotion(prevClip, curClip.xy / curClip.w, size);
    } else {
        motion = invalidHistoryMotion(size);
    }

    // Guide buffers: first-hit or coherently replaced attributes consumed by the denoiser/DLSS-RR.
    gNormal[pix] = float4(gv_normal, gv_rough);
    gAlbedo[pix] = float4(gv_albedo, gv_emissive ? 1.0 : 0.0);
    gDepth[pix] = depth;
    gMotion[pix] = motion;
    gSpecAlbedo[pix] = float4(specAlbedo, 1.0);
    gSpecMotion[pix] = specMotion;
}
