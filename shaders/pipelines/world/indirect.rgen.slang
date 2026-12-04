// Indirect pass of the wavefront renderer.
//
// Resumes the continuations the primary pass queued and runs the bounce loop: NEE toward the sun, RIS
// emitter lighting, thin-surface SSS, BSDF continuation and Russian roulette. It captures no guides and
// owns no motion vectors — guides and primary are deliberately absent from the include list
// below, so guide state cannot leak into this pass by accident.
//
// Lighting is iterative here rather than recursive from closest-hit, so maxRayRecursionDepth stays 1.
// At each surface vertex:
//   * NEE toward the sun — a single analytic directional light, gated by one hit-object visibility
//     query (TerminateOnFirstHit | SkipClosestHit). Lambertian BRDF = albedo/PI.
//   * a cosine-weighted Lambertian continuation ray (throughput *= albedo; the PI and cos cancel).
// Sky / ambient light needs no separate AO pass: continuation rays that escape land in world.rmiss,
// which returns sky radiance — so soft sky fill and contact AO both fall out of the path integral.
//
// Each frame emits a single SPP-averaged (still noisy) estimate; temporal convergence is the denoiser's
// job. With RR disabled the output is the raw noisy path trace — a reference view, not a converged
// image. Output is scene-linear ACEScg HDR (R16G16B16A16_SFLOAT); display mapping happens afterward.
//
// The build emits an ordinary TraceRay fallback and an optional EXT SER variant from this source.
import world_common;
import world_core;
import math;
import medium;
import segment;
import water;
import trace;
#ifdef CAUSTICA_ENABLE_EXT_SER
import trace_ser;
#endif
import lighting;
import viewmodel_lights;
import sky;
import bindings;
import foveation;

static const float GLINT_RADIANCE_SCALE = 300.0; // cd/m² at full texture intensity
static const uint MIN_HAND_SKY_SAMPLES_PER_PIXEL = 8u;

uint diffuseContactArmMask(float3 origin, uint armLightingMask, inout uint seed) {
    if (armLightingMask != 0u) return armLightingMask;
    float contact = trackedContactWeight(origin);
    // Each path can visit only one arm pose. Sample the same transition as direct visibility.
    return contact >= 1.0 || (contact > 0.0 && rndf(seed) < contact) ? USE_TRACKED_ARMS : 0u;
}

bool exitsWater(Payload surface) {
    return surface.hitT >= 0.0
            && (surface.flags & PAYLOAD_MATERIAL_MASK) == MATERIAL_WATER
            && (surface.flags & PAYLOAD_DIELECTRIC_ENTERING) == 0u;
}

float3 sampleSubmergedSky(uint mask, float3 origin, float3 direction, MediumStack medium,
                          float rayConeWidth, float rayConeSpread) {
    Payload surface = traceGuideHit(mask, origin, 0.0, direction, 10000.0, rayConeWidth, rayConeSpread);
    // A submerged sky connection must cross an actual water exit. A miss in streamed water has
    // no known exit, and any nearer scene surface belongs to the ordinary indirect integrator.
    if (!exitsWater(surface)) {
        return float3(0.0);
    }
    float3 exitPos = origin + direction * surface.hitT;
    float3 geometricNormal = unpackNormal(surface);
    float exitConeWidth = max(rayConeWidth + rayConeSpread * surface.hitT, RAY_CONE_MIN_WIDTH);
    float3 exitNormal = waterInterfaceNormal(geometricNormal, exitPos, direction, exitConeWidth);
    float3 airDir = refract(direction, exitNormal, medium.current.ior / medium.outer.ior);
    if (dot(airDir, geometricNormal) >= 0.0) return float3(0.0);

    float fresnel = fresnelDielectric(saturate(dot(-direction, exitNormal)), medium.current.ior, medium.outer.ior);
    airDir = normalize(airDir);
    float3 airOrigin = offsetSurfaceOrigin(exitPos, geometricNormal, airDir, SURF_BIAS);
    return (1.0 - fresnel) * exp(-medium.current.extinction * surface.hitT)
            * traceDiffuseSky(mask, airOrigin, airDir);
}

float3 sampleHandDiffuseSky(float3 origin, float3 normal, float3 geometricNormal,
                            MediumStack medium, float rayConeWidth, float rayConeSpread,
                            uint sampleIndex, uint seed) {
    uint spp = max(worldPush.spp, 1u);
    uint budget = max(MIN_HAND_SKY_SAMPLES_PER_PIXEL, spp);
    // Split the pixel's sky directions across its path samples so raising SPP does not multiply
    // the low-SPP sky sampling budget.
    uint samples = budget / spp + (sampleIndex % spp < budget % spp ? 1u : 0u);
    uint mask = shadowCullMask(true) | USE_TRACKED_ARMS;
    float3 sum = float3(0.0);
    for (uint i = 0u; i < samples; ++i) {
        float radiusSample = rndf(seed);
        float azimuthSample = (float(i) + rndf(seed)) / float(samples);
        float3 direction = cosineDir(normal, float2(radiusSample, azimuthSample));
        if (dot(geometricNormal, direction) > 0.0) {
            sum += medium.current.water
                    ? sampleSubmergedSky(mask, origin, direction, medium, rayConeWidth, rayConeSpread)
                    : traceDiffuseSky(mask, origin, direction);
        }
    }
    // With cosine-weighted sampling, the Lambertian BRDF and PDF leave only diffuse albedo.
    return sum / float(samples);
}

float3 celestialVisibility(uint mask, float3 hitPos, float3 geometricNormal, float3 skyDirection,
                           Medium receiverMedium, bool trackedReceiver, bool waterWaves,
                           float rayConeWidth, float rayConeSpread, out float3 lightDirection) {
    lightDirection = skyDirection;
    if (trackedReceiver && receiverMedium.water && waterWaves && skyDirection.y > 0.0) {
        // Through the horizontal interface, Snell's law bends the light toward the vertical.
        // The wave Jacobian supplies the focusing around this connection at the meshed water exit.
        float3 waterDirection = -refract(-skyDirection, float3(0.0, 1.0, 0.0),
                                        1.0 / receiverMedium.ior);
        float3 waterOrigin = offsetSurfaceOrigin(hitPos, geometricNormal, waterDirection, SURF_BIAS);
        Payload surface = traceGuideHit(mask, waterOrigin, RAY_TMIN, waterDirection, 10000.0,
                                        rayConeWidth, rayConeSpread);
        float3 waterNormal = -unpackNormal(surface);
        if (exitsWater(surface) && waterNormal.y > 0.5 && dot(waterNormal, skyDirection) > 0.0) {
            lightDirection = waterDirection;
            float3 exitPos = waterOrigin + waterDirection * surface.hitT;
            float3 skyOrigin = offsetSurfaceOrigin(exitPos, waterNormal, skyDirection, SURF_BIAS);
            VisibilityResult sky = visibility(mask, skyOrigin, skyDirection, 10000.0);
            if (!any(sky.transmittance > 0.0)) return float3(0.0);
            return sky.transmittance * waterShadowTransmittance(unpackAlbedo(surface))
                    * waterCaustic(exitPos, skyDirection, exitPos.y - hitPos.y);
        }
    }

    float3 origin = offsetSurfaceOrigin(hitPos, geometricNormal, skyDirection, SURF_BIAS);
    VisibilityResult shadow = visibility(mask, origin, skyDirection, 10000.0);
    // The nearest outward crossing also establishes water at a tracked receiver near the surface.
    if (waterWaves && (receiverMedium.water || trackedReceiver) && shadow.waterExitT > 0.0
            && any(shadow.transmittance > 0.0)) {
        float3 exitPos = origin + skyDirection * shadow.waterExitT;
        shadow.transmittance *= waterCaustic(exitPos, skyDirection, exitPos.y - hitPos.y);
    }
    return shadow.transmittance;
}

// Atmospheric transmittance LUT (RtSkyLut), also bound to world.rmiss at the same binding: raygen reads it
// to colour the NEE sun/moonlight, the miss shader reads it to tint the visible discs and stars.
public float3 tracePath(PathSegment seg, uint2 pix, uint sampleIndex) {
    float3 L = float3(0.0, 0.0, 0.0);
    float3 ro = seg.ro;
    float3 rd = seg.rd;
    float3 throughput = seg.throughput;
    // Pass A is fixed at one sample per pixel. Decorrelate each Pass B resample here so configured SPP
    // produces independent lighting/BSDF paths from the shared terminal continuation.
    uint seed = seg.seed ^ sampleIndex * 2246822519u;
    seed = pcg(seed);
    float rayConeWidth = seg.rayConeWidth;
    float rayConeSpread = max(seg.rayConeSpread, RAY_CONE_MIN_SPREAD);
    int maxBounces = int(worldPush.maxBounces);
    int rrStart = maxBounces <= 3 ? 1 : 2;
    // RIS emitter NEE: direct lighting from block emitters is active when lights are published and the
    // candidate count is non-zero. Otherwise emitters contribute only when a path hits them.
    bool risOn = worldPush.risCandidates > 0u && worldPush.lightCount > 0u && pc.lightBufAddr != 0;
    // Independent light-proposal RNG. Screen-space coherent selection is intentionally deferred until
    // there is a real presampled RIS tile buffer; direct sharing made tile-shaped lighting noise visible.
    // Measured: making a 16x16 tile share this seed recovers at most 1.3ms, so a future pool should share
    // the POOL rather than the seed — the win is in removing dependent loads, not in coherence.
    uint proposalSeed = pix.x * 1973u + pix.y * 9277u + 26699u
            ^ worldPush.frameIndex * 2654435761u ^ sampleIndex * 2246822519u;
    proposalSeed = pcg(proposalSeed);
    // The medium the segment starts in. For the camera segment that is water when the eye is submerged
    // (so the first ray already carries the right relative index and absorption); for a segment split off
    // a dielectric it is whatever the parent was travelling through.
    MediumStack medium = seg.medium;
    bool waterWaves = (worldPush.flags & 16u) != 0u; // animated wave-normal perturbation
    // Sky-disc gate (see world.rmiss): the sun/moon disc is shown to the primary ray and to rays spawned
    // by a specular/dielectric bounce (mirror reflections + refractions of the sun/moon), but hidden from
    // diffuse-sampled continuation rays — those are already covered by the sun NEE, so the tiny disc
    // would be a double-counted firefly. Reset true on every specular/water bounce, false on a diffuse one.
    bool showCelestial = seg.showCelestial;
    bool viewModelPath = seg.viewModelPath;
    bool cameraTransmission = seg.cameraTransmission;
    uint insideHeldSlots = seg.insideHeldSlots;
    bool viewModelDiffuseSegment = false;
    uint diffuseArmMask = 0u;
    bool skipDiffuseSky = false;
    uint excludedHeldSlots = seg.excludedHeldSlots;
    bool sampledViewModelLights = false;
    bool hasViewModelLights = worldPush.viewModelLightTriangles > 0u || worldPush.viewModelLightFootprintCount > 0u;
    uint viewModelLightSeed = seed ^ 0x913e27a9u;
    // Pass B treats every hit it sees as one indirect-depth step, regardless of material or selected
    // continuation lobe. Deliberately start at zero instead of seg.bounce: the first hit of either
    // queued split branch is still the primary-terminal shading point. Hits 0 and 1 retain SSS; RIS
    // remains active with its full configured candidate count at every hit. Pass A's primary/interface
    // prefix is outside this SSS quality budget.
    int indirectDepth = 0;
    float2 size = float2(DispatchRaysDimensions().xy);
    float2 ndc = ((float2(pix) + 0.5) / size + worldPush.jitter / size) * 2.0 - 1.0;
    for (int bounce = seg.bounce; bounce <= maxBounces; bounce++) {
        // Radiance SBT records run any-hit only for true alpha cutout. Translucent/water go straight to
        // closest-hit for dielectric handling. Geometry is double-sided; the chit flips the normal.
        if (bounce != 0 || !traceForegroundViewModel(ro, rd, ndc, rayConeWidth, rayConeSpread)) {
            bool directView = bounce == 0;
            // A transmitted camera ray sees the real tracked meshes. Internal reflections keep that
            // geometry until the ray crosses back out of the enclosing held glass.
            bool cameraGeometry = directView || cameraTransmission || insideHeldSlots != 0u;
            uint mask = directView ? cameraCullMask() : (cameraGeometry
                    ? cameraTransmissionCullMask() : secondaryRadianceCullMask(viewModelPath, showCelestial));
            if (viewModelDiffuseSegment || skipDiffuseSky) mask = shadowCullMask(true);
            mask |= diffuseArmMask;
#ifdef CAUSTICA_ENABLE_EXT_SER
            // Keep roulette eligibility and the path cap in separate coherence groups.
            uint pathPhaseHint = bounce >= maxBounces ? 2u : (bounce >= rrStart ? 1u : 0u);
            traceRadianceReordered(mask, ro, 0.0, rd, 10000.0,
                                   showCelestial, rayConeWidth, rayConeSpread, pathPhaseHint,
                                   cameraGeometry, excludedHeldSlots & ~insideHeldSlots, skipDiffuseSky);
#else
            traceRadiance(mask, ro, 0.0, rd, 10000.0, showCelestial, rayConeWidth, rayConeSpread,
                          cameraGeometry, excludedHeldSlots & ~insideHeldSlots, skipDiffuseSky);
#endif
        }
        if (payload.hitT < 0.0) {
            // A ray still in water should leave through a water interface. A miss instead means the
            // streamed/open volume has no known exit; do not reinterpret that unknown region as air
            // and reveal sky.
            if (medium.current.water) {
                break;
            }

            // world.rmiss writes sky radiance (gradient + sun/moon disc + stars) into the payload's
            // surface words as a full float3, so this is absolute scene units with nothing to undo. The
            // packed show-celestial flag decides whether this path segment may see the bright disc.
            L += throughput * payloadSky();
            break;
        }

        // Beer–Lambert: attenuate along the segment just travelled by the medium it lay inside. Applies
        // to every hit reached while inside a volume dielectric (its own exit face, or whatever content
        // lies within it), shifting the transmitted radiance with distance. Air's extinction is zero, so
        // the ordinary case costs one comparison.
        initializeCameraGlass(bounce, medium, throughput, insideHeldSlots);
        if (any(medium.current.extinction > 0.0)) {
            throughput *= exp(-medium.current.extinction * payload.hitT);
        }

        float3 n = payloadNormal(); // oriented toward the incoming ray by the closest-hit
        float3 hitPos = ro + rd * payload.hitT;
        rayConeWidth = max(rayConeWidth + rayConeSpread * max(payload.hitT, 0.0), RAY_CONE_MIN_WIDTH);
        uint material = payloadMaterial();
        bool sampledSkyThroughExit = viewModelDiffuseSegment && skipDiffuseSky && medium.current.water
                && material == MATERIAL_WATER && !payloadDielectricEntering();
        uint incomingArmMask = diffuseArmMask;
        viewModelDiffuseSegment = false;
        diffuseArmMask = 0u;
        skipDiffuseSky = false;
        uint heldSlot = payloadHeldSlot();
        bool viewModelHit = payloadViewModel();
        bool trackedHit = isTrackedViewModel(viewModelHit);
        bool trackedArm = trackedHit && (payload.flags & PAYLOAD_TRACKED_ARM) != 0u;
        bool sampledEmitterHit = sampledViewModelLights && (payload.flags & PAYLOAD_VIEW_MODEL_LIGHT) != 0u;
        sampledViewModelLights = false;
        viewModelPath = viewModelPath || viewModelHit;
        uint armLightingMask = bounce == 0 && trackedHit ? USE_TRACKED_ARMS : 0u;
        uint shadowMask = shadowCullMask(viewModelHit) | armLightingMask;
        // Held emitters sample the actual tracked mesh. Keep it in the visibility query and
        // filter its duplicate avatar attachment; world receivers still get the avatar arms.
        uint heldLightShadowMask = shadowMask | trackedGeometryMask();
        int hitDepth = indirectDepth++;

        // Minecraft's glint blend adds the squared source color at the visible item surface.
        // Convert that artistic overlay to scene radiance without participating in light sampling.
        if (showCelestial && payloadGlint()) {
            uint packed = payload.rayCone;
            float3 glint = float3(packed & 255u, (packed >> 8u) & 255u, (packed >> 16u) & 255u)
                    * (worldPush.glintStrength / 255.0);
            L += throughput * bt709ToAcesCg(srgbToLinear(glint * glint)) * GLINT_RADIANCE_SCALE;
        }

        // ---- Dielectric interface: water, stained glass, ice. ONE handler and one behaviour — every
        // dielectric is a volume. Fresnel from the relative index across the face, then reflect or
        // refract; no diffuse response and no sun NEE, because the surface is specular. Transmission
        // pushes or pops a participating medium, and the segment travelled inside it is attenuated by
        // that medium's extinction rather than by a tint multiply at the interface.
        //
        // Water is the only material that adds anything: the animated wave normal, and a medium marked
        // for the caustic term. Which side of the face we are on comes from the geometry
        // (payloadDielectricEntering), so a stray or missing face cannot desync the medium for the rest
        // of the path.
        if (material == MATERIAL_WATER || material == MATERIAL_DIELECTRIC) {
            // A dielectric has no local shading term. At the path cap its continuation cannot be traced,
            // so avoid computing an unused Fresnel choice, medium update, and roulette step.
            if (bounce >= maxBounces) {
                break;
            }
            bool isWater = material == MATERIAL_WATER;
            bool heldFilter = payloadHeldDielectric();
            bool entering = payloadDielectricEntering();
            float3 tint = payloadAlbedo();
            float transmission = clamp(payloadTransmission(), 0.0, 1.0);

            // Ripple the (near-flat) surface normal before any Fresnel/guide use → glints, broken
            // reflections, wobbling refraction. The wave domain is world-stable: rebased hit XZ plus the
            // pushed anchor (terrain origin mod 4096) survives the per-move terrain rebase.
            float3 geometricNormal = n; // unrippled; ray origins offset along this
            if (isWater) {
                n = waterInterfaceNormal(geometricNormal, hitPos, rd, rayConeWidth);
            }

            // The medium this face opens into, and the one it returns to on the way out — which is what
            // the stack remembers.
            Medium entered = makeDielectricMedium(isWater, max(payloadIor(), 1.0), tint, transmission, heldFilter);
            float etaI = medium.current.ior;
            float etaT = entering ? entered.ior : medium.outer.ior;

            float cosI = clamp(dot(-rd, n), 0.0, 1.0);
            float F = fresnelDielectric(cosI, etaI, etaT);
            float3 transmittedDir = refract(rd, n, etaI / etaT);
            // The translucent terrain layer is recessed by TRANSLUCENT_INSET (RtTerrainMesher), so a
            // glass/ice face touching a slab or stair sits a hair behind that neighbour's surface. A full
            // SURF_BIAS would restart the transmitted ray past the neighbour and see through it. Water
            // comes from the fluid mesher, which applies no inset, so it takes the ordinary bias.
            float transmitBias = isWater ? SURF_BIAS : INSET_TRANSMIT_BIAS;

            bool chooseReflection = rndf(seed) < F;
            if (chooseReflection) {
                rd = reflect(rd, n);
                ro = offsetSurfaceOrigin(hitPos, geometricNormal, rd, SURF_BIAS);
                cameraTransmission = false;
                // Keep the reflected source excluded through later specular and transmitted legs.
                excludedHeldSlots |= heldSlot;
            } else {
                if (dot(transmittedDir, transmittedDir) <= 0.0) break; // TIR with F < 1 cannot happen
                rd = normalize(transmittedDir);
                ro = offsetSurfaceOrigin(hitPos, geometricNormal, rd, transmitBias);
                // The arm's sky probes already account for this single water-to-air crossing.
                // Keep celestial discs and any scene hit along the post-exit segment.
                skipDiffuseSky = sampledSkyThroughExit && dot(rd, geometricNormal) < 0.0;
                if (skipDiffuseSky) diffuseArmMask = incomingArmMask;
                if (bounce == 0 && viewModelHit && heldFilter) cameraTransmission = true;
                // Volumes attenuate over distance. A held filter contributes its tint once at entry.
                if (entering) {
                    if (heldFilter) throughput *= dielectricTransmittance(tint, transmission);
                    mediumPush(medium, entered);
                } else {
                    mediumPop(medium);
                }
                if (heldFilter && viewModelHit) {
                    insideHeldSlots = crossTrackedDielectric(insideHeldSlots, heldSlot, entering);
                }
            }
            showCelestial = true; // specular interface: the continuation ray may see the sun/moon disc
            if (bounce >= rrStart) {
                float q = clamp(max(throughput.r, max(throughput.g, throughput.b)), 0.02, 1.0);
                if (rndf(seed) > q) {
                    break;
                }
                throughput /= q;
            }
            continue;
        }

        // Particles (material == 2): camera-facing receiver billboard. The instance mask keeps particles
        // off secondary rays, so this only fires at bounce 0; they receive direct light and one diffuse
        // path continuation into the scene, but never appear in shadows/reflections/GI or emit radiance.
        if (material == MATERIAL_PARTICLE) {
            float3 albedo = payloadAlbedo();
            if (hasViewModelLights) {
                L += throughput * shadeViewModelLights(hitPos, n, n, -rd, albedo,
                        true, 0.0, heldLightShadowMask, viewModelLightSeed);
            }

            float3 lightDir = celestialLight.dir;
            float lightHalfAngle = celestialLight.halfAngle;
            if (lightHalfAngle > 0.0) {
                lightDir = sampleSquare(lightDir, lightHalfAngle, seed);
            }
            // Billboards are effectively two-sided receivers. Bias from the side facing the light; shadow
            // rays exclude particles anyway, but this keeps the origin sane when the light is behind the
            // camera side.
            float signedNdl = dot(n, lightDir);
            float ndl = abs(signedNdl);
            if (ndl > 0.0) {
                float3 shadowOrigin = hitPos + (signedNdl >= 0.0 ? n : -n) * SURF_BIAS;
                float3 vis = visibility(shadowMask, shadowOrigin, lightDir, 10000.0).transmittance;
                if (max(vis.r, max(vis.g, vis.b)) > 0.0) {
                    L += throughput * albedo * INV_PI * celestialLight.illuminance * ndl * vis;
                }
            }

            // RIS direct lighting from block emitters (lava, glowstone, torches, ...) — same reservoir
            // sampler as terrain/entities, but two-sided: a billboard has no back face, so light
            // striking either side of the quad should still land (matches the sun/moon NEE above).
            if (risOn) {
                float3 v = -rd;
                Reservoir r = risInitial(hitPos, n, v, rd, albedo, float3(0.0, 0.0, 0.0), 1.0,
                                         true, 0.0, seed, proposalSeed);
                L += throughput * shadeReservoir(r, hitPos, n, v, rd, albedo, float3(0.0, 0.0, 0.0), 1.0,
                                                 true, 0.0, shadowMask, n);
            }

            if (bounce >= maxBounces) {
                break;
            }
            throughput *= albedo;
            ro = hitPos + n * SURF_BIAS;
            rd = cosineDir(n, seed);
            cameraTransmission = false;
            excludedHeldSlots = 0u;
            rayConeSpread = max(rayConeSpread, RAY_CONE_DIFFUSE_SPREAD);
            showCelestial = false; // diffuse receiver: direct sun/moon was handled by NEE above
            sampledViewModelLights = hasViewModelLights;
            diffuseArmMask = diffuseContactArmMask(ro, armLightingMask, seed);
            continue;
        }

        float3 albedo = payloadAlbedo();
        float sss = payloadSss(); // LabPBR SSS strength (0 when absent)
        float activeSss = hitDepth <= MAX_SSS_INDIRECT_DEPTH ? sss : 0.0;
        float3 biasNormal = trackedHit ? unpackGeometricNormal(payload.iorTransmission) : n;
        float3 p = hitPos + biasNormal * SURF_BIAS;
        float3 v = -rd; // view direction (toward the camera / incoming ray)

        // Material split. Metals tint F0 by albedo and have no diffuse lobe; dielectrics use a fixed
        // 0.04 F0, sourced from the chit (LabPBR custom/metal F0, or the dielectric default it applies).
        float rough = clamp(payloadRoughness(), 0.0, 1.0);
        float metal = clamp(payloadMetalness(), 0.0, 1.0);
        // Unresolvably tight lobes become exact delta mirrors; everything else keeps its authored value.
        // Snapping to 0 also propagates into the guide buffers, which is what tells RR to hold the
        // reflection sharp instead of accumulating it as a glossy lobe.
        bool exactSpecular = isDeltaAlpha(rough);
        rough = exactSpecular ? 0.0 : rough;
        float3 diffAlb = albedo * (1.0 - metal);
        float3 F0 = payload.f0;

        // Sample diffuse light from the tracked mesh. Glossy and mirror paths gather its emission
        // at the actual intersection, which also preserves the authored specular lobe.
        if (hasViewModelLights) {
            L += throughput * shadeViewModelLights(hitPos, n, biasNormal, v, diffAlb,
                    false, activeSss, heldLightShadowMask, viewModelLightSeed);
        }

        // Emissive surfaces (lava, glowstone, torches, ...) add radiance directly, colored by albedo.
        // RIS emitter NEE: the direct-hit emission term is gated only for emitters RIS actually samples
        // (payload emitter-in-list bit) — and then only off diffuse continuation rays (showCelestial
        // false), which the previous vertex's RIS already accounted for; the primary ray and
        // specular/dielectric bounces (showCelestial true) still add it, since no emitter NEE happened
        // along those. Emitters NOT in the light buffer (sparse/sub-threshold footprints, entities) are
        // never NEE-sampled, so they always gather — bit-identical to the no-NEE path, no energy lost.
        // Emission is already the full HDR luminance (look-package baseline or absolute cd/m² override
        // multiplier baked in Java at material-compile time — see MaterialHeader.features packing).
        float emission = payloadEmission();
        // One gate drives both the RIS call below and the direct-hit emission suppression here. They must
        // agree: gateEmitter exists only because RIS already accounted for this emitter, so a bounce where
        // RIS is skipped must also gather emission directly or that light is lost outright.
        bool gateEmitter = risOn && payloadEmitterInList();
        if (emission > 0.0 && !sampledEmitterHit && (!gateEmitter || showCelestial)) {
            L += throughput * albedo * emission;
        }

        // Jitter the celestial disc for soft shadows. Evaluate the BRDF using the direction at the
        // receiver, which can differ from the air-side direction through a water interface.
        float3 skyDirection = celestialLight.dir;
        float lightHalfAngle = celestialLight.halfAngle;
        if (lightHalfAngle > 0.0) {
            skyDirection = sampleSquare(skyDirection, lightHalfAngle, seed);
        }
        float3 lightDir = skyDirection;
        float ndl = dot(n, lightDir);
        float3 vis = float3(0.0);
        if (ndl > 0.0 || (activeSss > 0.0 && ndl < 0.0)
                || (trackedHit && medium.current.water && waterWaves && skyDirection.y > 0.0)) {
            vis = celestialVisibility(shadowMask, hitPos, biasNormal, skyDirection, medium.current,
                                      trackedHit, waterWaves, rayConeWidth, rayConeSpread, lightDir);
            ndl = dot(n, lightDir);
        }
        if (ndl > 0.0 && any(vis > 0.0)) {
            float3 brdf = diffAlb * INV_PI; // Lambertian diffuse (f = albedo/PI)
            float3 h = normalize(lightDir + v);
            float ndh = max(0.0, dot(n, h));
            float ndv = max(1.0e-4, dot(n, v));
            float vdh = max(0.0, dot(v, h));
            float D = ggxD(ndh, rough);
            float G = ggxG1(ndv, rough) * ggxG1(ndl, rough); // separable Smith masking
            float3 F = fresnelSchlick(vdh, F0);
            brdf += (D * G) * F / (4.0 * ndv * ndl); // Cook–Torrance specular
            L += throughput * brdf * celestialLight.illuminance * ndl * vis;
        }

        // RIS direct lighting from block emitters (single-frame only, no temporal reservoir reuse).
        // Front lobe + SSS backlighting are resampled together and share ONE shadow ray — a light can
        // only be in front of n or behind it, never both, so combining them into one target function is
        // exact, not an approximation. The SSS term is gated off past MAX_SSS_INDIRECT_DEPTH by passing
        // sss=0 there (falls back to plain front-only RIS).
        if (risOn) {
            Reservoir r = risInitial(hitPos, n, v, rd, diffAlb, F0, rough, false, activeSss,
                                     seed, proposalSeed);
            L += throughput * shadeReservoir(r, hitPos, n, v, rd, diffAlb, F0, rough, false,
                                             activeSss, shadowMask, biasNormal);
        }

        // Thin-surface backscatter uses the same transmitted celestial sample as the front lobe.
        if (activeSss > 0.0 && ndl < 0.0 && any(vis > 0.0)) {
            float cosT = dot(lightDir, rd);
            L += throughput * diffAlb * activeSss * SSS_STRENGTH * hg(cosT, SSS_G)
                    * -ndl * celestialLight.illuminance * vis;
        }

        bool sampleHandSky = bounce == 0 && trackedArm
                && dot(n, n) >= 1.0e-8 && dot(biasNormal, biasNormal) >= 1.0e-8
                && (isClearAir(medium.current) || (medium.current.water && isClearAir(medium.outer)))
                && any(diffAlb > 0.0);
        if (sampleHandSky) {
            uint skySeed = seed ^ 0x6a09e667u;
            L += throughput * diffAlb * sampleHandDiffuseSky(p, n, biasNormal, medium,
                    rayConeWidth, max(rayConeSpread, RAY_CONE_DIFFUSE_SPREAD), sampleIndex, pcg(skySeed));
        }

        // Preserve all local lighting at the terminal hit, but do not sample a continuation that the
        // bounce loop cannot trace.
        if (bounce >= maxBounces) {
            break;
        }

        // Indirect continuation: importance-sample the diffuse OR the GGX specular lobe, chosen by their
        // relative reflectance.
        float ps = exactSpecular && luminance(diffAlb) <= 1.0e-6
                       ? 1.0
                       : clamp(luminance(F0) / (luminance(F0) + luminance(diffAlb) + 1.0e-4), 0.1, 0.9);
        if (rndf(seed) < ps) {
            float3 l;
            if (exactSpecular) {
                // Authored zero is a delta distribution, not a narrow finite GGX lobe. This avoids the
                // degenerate VNDF at alpha=0 and preserves a genuinely sharp reflection without a floor.
                l = reflect(rd, n);
                throughput *= fresnelSchlick(clamp(dot(n, v), 0.0, 1.0), F0) / ps;
            } else {
                float3 h = sampleGGXVNDF(n, v, rough, seed);
                l = reflect(rd, h); // rd = -v: reflect the incoming ray about the microfacet normal
                float ndl2 = dot(n, l);
                if (ndl2 <= 0.0) {
                    break; // microfacet reflects below the surface: terminate this path
                }
                // VNDF + separable Smith ⇒ weight = F · G2/G1(v) = F · G1(l); divide by the lobe pdf ps.
                float3 F = fresnelSchlick(max(0.0, dot(v, h)), F0);
                throughput *= F * ggxG1(ndl2, rough) / ps;
                rayConeSpread = max(rayConeSpread, rough * RAY_CONE_GLOSSY_SPREAD_SCALE);
            }
            if (trackedHit && dot(biasNormal, l) <= 0.0) break;
            ro = p;
            rd = l;
            cameraTransmission = false;
            excludedHeldSlots |= heldSlot;
            showCelestial = true; // specular lobe: this ray is a (glossy) mirror — show the disc
        } else {
            throughput *= diffAlb / (1.0 - ps);
            ro = p;
            rd = cosineDir(n, seed);
            if (trackedHit && dot(biasNormal, rd) <= 0.0) break;
            cameraTransmission = false;
            excludedHeldSlots = 0u;
            rayConeSpread = max(rayConeSpread, RAY_CONE_DIFFUSE_SPREAD);
            showCelestial = false; // diffuse lobe: disc covered by NEE, hide it (anti-firefly)
            sampledViewModelLights = hasViewModelLights;
            // A controller arm or item uses its real poses for local diffuse occlusion. Keep the
            // body model for specular paths, including reflections inside the held item.
            viewModelDiffuseSegment = trackedHit;
            diffuseArmMask = diffuseContactArmMask(ro, armLightingMask, seed);
            skipDiffuseSky = sampleHandSky;
        }

        // Russian roulette on deeper bounces: survive with prob = max channel, rescale survivors.
        if (bounce >= rrStart) {
            float q = clamp(max(throughput.r, max(throughput.g, throughput.b)), 0.02, 1.0);
            if (rndf(seed) > q) {
                break;
            }
            throughput /= q;
        }
    }
    return L;
}

[shader("raygeneration")]
void main() {
    worldPush = ConstPtr<WorldPush>(pc.worldPushAddr)[0];
    uint2 dispatchIndex = DispatchRaysIndex().xy;
    uint2 dimensions = DispatchRaysDimensions().xy;
    int2 pix = int2(dispatchIndex);
    uint pixelIndex = dispatchIndex.y * dimensions.x + dispatchIndex.x;
    ConstPtr<PackedPathSegment> queue = ConstPtr<PackedPathSegment>(pc.pathQueueAddr);

    // Water and tracked glass need independent radiance and motion at each layer's projection.
    if ((worldPush.flags & 32u) != 0u
            && (queue[pixelIndex].pathFlags
                & (PATH_PRIMARY_VR_WATER | PATH_PRIMARY_VR_HELD_GLASS | PATH_TRANSMITTED_VR_WATER)) == 0u) {
        float2 size = float2(dimensions);
        float2 uv = (float2(pix) + 0.5) / size + worldPush.jitter / size;
        float4x4 wideToInset = worldPush.wideToInset;
        float2 insetUv = projectInsetUv(uv, wideToInset);
        // Keep independently traced radiance through the blend and its reconstruction neighbourhood.
        // The primary pass still writes Wide's dense geometry and motion guides at its own jitter.
        if (insetEdgeDistance(insetUv) >= INSET_BLEND_WIDTH + 0.06) {
            float2 pad = 8.0 / size;
            if (insetEdgeDistance(projectInsetUv(uv - pad, wideToInset)) >= INSET_BLEND_WIDTH
                    && insetEdgeDistance(projectInsetUv(uv + pad, wideToInset)) >= INSET_BLEND_WIDTH
                    && insetEdgeDistance(projectInsetUv(uv + float2(-pad.x, pad.y), wideToInset)) >= INSET_BLEND_WIDTH
                    && insetEdgeDistance(projectInsetUv(uv + float2(pad.x, -pad.y), wideToInset)) >= INSET_BLEND_WIDTH) {
                outImage[pix] = insetRadiance.SampleLevel(insetUv, 0.0);
                return;
            }
        }
    }
    // Derive this dispatch's directional light once. The same transmittance LUT drives terrain lighting
    // and the visible sun/moon, keeping atmospheric tint consistent across both consumers.
    celestialLight = dominantCelestialLight(skyState(worldPush), transmittanceLut);
    // The path integral is ACEScg end to end; sky.slang works in linear BT.709, so this is the one seam.
    celestialLight.illuminance = bt709ToAcesCg(celestialLight.illuminance);
    uint spp = max(worldPush.spp, 1u);
    float3 frameRadiance = float3(0.0, 0.0, 0.0);
    uint recordIndex = pixelIndex;
    for (uint leaf = 0u; leaf < MAX_PATH_SEGMENTS; ++leaf) {
        PackedPathSegment packed = queue[recordIndex];
        PathSegment segment = unpackPathSegment(packed);
        for (uint s = 0u; s < spp; ++s) {
            frameRadiance += tracePath(segment, uint2(pix), s + leaf * spp);
        }
        if (packed.nextRecord == PATH_NO_NEXT) {
            break;
        }
        recordIndex = packed.nextRecord;
    }
    // Pre-exposure is applied here and nowhere else: the entire path-traced result above is in absolute
    // scene units, and only the fp16 store is normalized.
    //
    // outImage is rgba16f, so anything over 65504 would round to +inf and propagate as NaN
    // through the denoiser. Pre-exposed, it only bites when a pixel would render >65504x mid-grey — the
    // sun mid-transition, a firefly off a tiny emitter — and ACES 2.0 renders anything a few EV over
    // white as white, so it costs nothing visible.
    float3 stored = frameRadiance * (worldPush.preExposure / float(spp));
    outImage[pix] = float4(clamp(stored, float3(0.0), float3(HALF_MAX)), 1.0);
}
