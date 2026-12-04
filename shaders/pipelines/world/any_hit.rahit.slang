// Any-hit alpha/tint handling. Radiance rays only invoke this for true alpha cutout. Shadow rays invoke it
// for cutout, translucent, and water buckets so those materials can pass/tint sunlight without closest-hit.
//  * terrain (per-section): InstanceID() indexes the section table → uv buffers, interpolate the atlas
//    UV, discard below the cutoff (leaves/grass/glass see-through).
//  * entity (ENTITY_BIT): InstanceID() (low bits) indexes the entity geometry table → interpolate the
//    entity UV, sample the per-prim bindless entity texture, discard transparent texels (so entity
//    cutout — hat/jacket overlays, eyes, capes, … — is see-through). Accepted hits fall through to the
//    closest-hit. Opaque entity geometry bypasses this shader; every alpha/transmissive material shares
//    one non-opaque geometry and routes here through its SBT record.
//
// Radiance and shadow rays share the exact Payload ABI, as Vulkan requires for every stage reachable by
// a trace. Shadow traversal uses albedo.rgb as accumulated transmittance and hitT as the nearest-water
// crossing, with its orientation in iorTransmission; radiance cutout paths leave those fields alone.
import world_common;
import math;
import bindings;
import material_emission;

static const float ALPHA_CUTOFF = 0.5;        // terrain (matches the cutout block models)
// Faint baseline extinction added to every translucent hit regardless of its color, so perfectly clear
// glass/ice still dims a shadow ray a little instead of being fully invisible to it (real glass isn't a
// perfect transmitter either). Additive with the color-derived extinction below, not a floor/clamp — a
// tinted pane still absorbs its own color on top of this.
static const float TRANSLUCENT_NEUTRAL_EXTINCTION = 0.15;

// Progressive 8x8 blue-noise-style alpha threshold pattern, with a golden-ratio temporal rotation. This keeps
// translucent entity hits stochastic, but trades per-pixel white noise for a stable spatial distribution
// that temporal upscaling can integrate with less sparkle.
static const float ALPHA_DITHER_8X8[64] = {
    0.281250, 0.968750, 0.375000, 0.859375, 0.250000, 0.937500, 0.406250, 0.812500,
    0.593750, 0.187500, 0.734375, 0.046875, 0.578125, 0.218750, 0.703125, 0.015625,
    0.453125, 0.765625, 0.328125, 0.921875, 0.484375, 0.796875, 0.343750, 0.890625,
    0.640625, 0.093750, 0.546875, 0.156250, 0.671875, 0.078125, 0.515625, 0.125000,
    0.265625, 0.953125, 0.421875, 0.828125, 0.296875, 0.984375, 0.390625, 0.843750,
    0.562500, 0.234375, 0.687500, 0.000000, 0.609375, 0.203125, 0.718750, 0.031250,
    0.468750, 0.781250, 0.359375, 0.875000, 0.437500, 0.750000, 0.312500, 0.906250,
    0.656250, 0.062500, 0.500000, 0.140625, 0.625000, 0.109375, 0.531250, 0.171875
};

float alphaDitherThreshold(uint salt) {
    uint2 p = (DispatchRaysIndex().xy + uint2(salt * 3u, salt * 5u)) & uint2(7u, 7u);
    float base = ALPHA_DITHER_8X8[int(p.y * 8u + p.x)];
    return frac(base + float((pc.frameIndex + salt) & 255u) * 0.61803398875);
}

void recordShadowWaterCrossing(inout Payload payload, float3 outwardNormal) {
    float distance = RayTCurrent();
    if (payload.hitT < 0.0 || distance < payload.hitT) {
        payload.hitT = distance;
        payload.iorTransmission = dot(WorldRayDirection(), outwardNormal) > 0.0 ? 1u : 0u;
    }
}

[shader("anyhit")]
void main(inout Payload payload, in BuiltInTriangleIntersectionAttributes attr) {
    uint pid = PrimitiveIndex();
    float2 attribs = attr.barycentrics;
    float3 bary = float3(1.0 - attribs.x - attribs.y, attribs.x, attribs.y);

    uint instanceKind = InstanceID() & (ENTITY_BIT | PARTICLE_BIT);
    if (instanceKind != 0u) {
        EntityGeom g = ConstPtr<EntityGeom>(pc.entityTableAddr)[InstanceID() & IDX_MASK];
        pid += g.triBase[GeometryIndex()];
        Prim epr = ConstPtr<Prim>(g.primAddr)[pid];
        if ((epr.materialId & ENTITY_PRIM_TRACKED_ARM) != 0u
                && (payload.flags & PAYLOAD_SKIP_TRACKED_ARM) != 0u) {
            IgnoreHit();
            return;
        }
        if ((epr.materialId & ENTITY_PRIM_AVATAR_ARM) != 0u
                && (payload.flags & PAYLOAD_SKIP_AVATAR_ARM) != 0u) {
            IgnoreHit();
            return;
        }
        uint itemSlot = entityPrimHeldSlot(epr.materialId);
        bool hideAvatarItem = (epr.materialId & ENTITY_PRIM_OWNER_HELD) != 0u
                && (payload.flags & PAYLOAD_SKIP_OWNER_HELD) != 0u;
        if (hideAvatarItem || (payloadHeldSlotFromFlags(payload.flags) & itemSlot) != 0u) {
            IgnoreHit();
            return;
        }
        // Opaque primitives in the any-hit bucket still retain their material opacity.
        if ((epr.materialId & ENTITY_PRIM_FORCE_OPAQUE) != 0u) return;
        ConstPtr<uint> indices = ConstPtr<uint>(g.idxAddr);
        ConstPtr<float2> uvs = ConstPtr<float2>(g.uvAddr);
        uint i0 = indices[3u * pid + 0u];
        uint i1 = indices[3u * pid + 1u];
        uint i2 = indices[3u * pid + 2u];
        float2 uv = bary.x * uvs[i0] + bary.y * uvs[i1] + bary.z * uvs[i2];
        int texSlot = int(epr.tint.w + 0.5);
        float4 texel = entityAlbedoTex[NonUniformResourceIndex(texSlot)].SampleLevel(uv, 0.0);
        bool stochasticAlpha = false;
        MaterialHeader materialHeader = {};
        if (instanceKind == ENTITY_BIT) {
            materialHeader = ConstPtr<MaterialHeader>(pc.materialTableAddr)[epr.materialId & ENTITY_PRIM_MATERIAL_MASK];
            stochasticAlpha = (materialHeader.features & MATERIAL_FEATURE_STOCHASTIC_ALPHA) != 0u;
        }
        // A clear dielectric texel still bounds the optical volume. Its alpha controls tint.
        bool shadowRay = (RayFlags() & RAY_FLAG_SKIP_CLOSEST_HIT_SHADER) != 0u
                && (payload.flags & PAYLOAD_SKY_PROBE) == 0u;
        if (instanceKind == ENTITY_BIT && materialHeader.model == MATERIAL_DIELECTRIC) {
            if (shadowRay) {
                bool heldFilter = g.viewModel != 0u || itemSlot != 0u;
                float3 normal = mul((float3x3)ObjectToWorld3x4(), epr.normal.xyz);
                if (!heldFilter || dot(WorldRayDirection(), normal) < 0.0) {
                    float3 tint709 = lerp(float3(1.0),
                            srgbToLinear(texel.rgb) * srgbToLinear(epr.tint.rgb), texel.a);
                    float3 tint = bt709ToAcesCg(tint709);
                    packAlbedo(payload, unpackAlbedo(payload) * saturate(tint) * saturate(materialHeader.params.w));
                }
                IgnoreHit();
            }
            return;
        }
        if (instanceKind == ENTITY_BIT && materialHeader.model == MATERIAL_WATER) {
            if (shadowRay) {
                float3 tint = bt709ToAcesCg(
                        srgbToLinear(texel.rgb) * srgbToLinear(epr.tint.rgb));
                packAlbedo(payload, unpackAlbedo(payload)
                        * waterShadowTransmittance(tint)
                        * clamp(materialHeader.params.w, 0.0, 1.0));
                recordShadowWaterCrossing(payload, mul((float3x3)ObjectToWorld3x4(), epr.normal.xyz));
                IgnoreHit();
            }
            return;
        }
        if (stochasticAlpha) {
            uint salt = pid * 1664525u
                    ^ (InstanceID() & IDX_MASK) * 1013904223u
                    ^ asuint(RayTCurrent());
            if (alphaDitherThreshold(salt) >= clamp(texel.a, 0.0, 1.0)) {
                IgnoreHit();
            }
        } else if (texel.a < ENTITY_ALPHA_CUTOFF) {
            IgnoreHit();
        }
        return;
    }

    Section sec = ConstPtr<Section>(pc.tableAddr)[InstanceID()];
    uint bucket = GeometryIndex();
    uint tri = pid + sec.triBase[bucket];

    // Water radiance rays use a closest-hit-only SBT record. Shadow rays run this record: tint sunlight by
    // the biome water color, then keep walking so submerged terrain is lit by colored transmission.
    if (bucket == BUCKET_WATER) {
        TerrainPrim pr = ConstPtr<TerrainPrim>(sec.primAddr)[tri];
        float3 tint = bt709ToAcesCg(srgbToLinear(pr.tint.rgb));
        packAlbedo(payload, unpackAlbedo(payload) * waterShadowTransmittance(tint));
        // The nearest oriented crossing identifies an exit regardless of any-hit traversal order.
        recordShadowWaterCrossing(payload, pr.normal.xyz);
        IgnoreHit();
    }

    // Translucent radiance rays use a closest-hit-only SBT record; shadow rays tint and pass through here.
    // This doesn't touch the atlas at all: a shadow ray only needs the pane's overall tint/opacity, so
    // MaterialHeader carries a precomputed whole-sprite average {r,g,b,a}; per-primitive biome tint is
    // applied here. The average is compiled once per resource epoch rather than copied per triangle.
    //
    // Modeled as Beer-Lambert absorption (matching the water medium in world.rgen): a per-channel
    // extinction derived from how dark the average is, scaled by the average alpha (how much of the
    // sprite is glass-colorant vs. see-through frame), so saturated panes darken transmitted light
    // non-linearly. Multiplying into the albedo view compounds correctly across stacked panes.
    if (bucket == BUCKET_TRANSLUCENT) {
        TerrainPrim pr = ConstPtr<TerrainPrim>(sec.primAddr)[tri];
        MaterialHeader materialHeader = ConstPtr<MaterialHeader>(pc.materialTableAddr)[pr.materialId];
        float3 avgColor = max(bt709ToAcesCg(
                materialHeader.average.rgb * srgbToLinear(pr.tint.rgb)), float3(1.0e-3));
        float3 colorExtinction = max(-log(avgColor), float3(0.0, 0.0, 0.0));
        // The neutral floor is a flat per-hit dimming, NOT scaled by alpha: vanilla clear glass has a low
        // natural alpha, so folding it into the alpha-scaled term crushed it to near-zero for exactly the
        // white/clear-glass case it's meant to cover.
        packAlbedo(payload, unpackAlbedo(payload)
                * exp(-colorExtinction * materialHeader.average.a - TRANSLUCENT_NEUTRAL_EXTINCTION));
        IgnoreHit();
    }

    // Cutout geometry: alpha from the atlas. PrimitiveIndex() restarts at 0 per geometry, so re-add this
    // bucket's triangle base to index the section's packed corner-UV array (3 UVs per triangle).
    ConstPtr<float2> uvs = ConstPtr<float2>(sec.uvAddr);
    float2 uv = bary.x * uvs[3u * tri + 0u] + bary.y * uvs[3u * tri + 1u] + bary.z * uvs[3u * tri + 2u];
    if (blockAlbedoAtlas.SampleLevel(uv, 0.0).a < ALPHA_CUTOFF) {
        IgnoreHit();
    }
}
