package dev.comfyfluffy.caustica.rt.entity;

import com.mojang.blaze3d.vertex.VertexConsumer;
import dev.comfyfluffy.caustica.rt.accel.RtAccel;
import dev.comfyfluffy.caustica.rt.material.RtMaterialRegistry;
import it.unimi.dsi.fastutil.floats.FloatArrayList;
import it.unimi.dsi.fastutil.ints.IntArrayList;
import java.util.BitSet;
import net.minecraft.client.resources.model.geometry.BakedQuad;
import org.joml.Matrix4f;
import org.joml.Vector3f;
import org.joml.Vector3fc;
import org.joml.Vector4f;

/**
 * A {@link VertexConsumer} that records the posed entity geometry vanilla emits — exactly the same bulk
 * {@code addVertex(x,y,z,color,u,v,overlay,light,nx,ny,nz)} that {@code ModelPart.Cube.compile} calls
 * (4 verts/quad → 2 triangles). {@link RtEntityCollector} drives it by calling
 * {@code model.renderToBuffer(pose, this, …)}.
 *
 * <p>Accumulators use the same layout as terrain's {@code SectionMesh} (positions, indices, atlas UV,
 * per-prim {@code {normal.xyz, emission}, {tint.rgb, albedoSlot}, {materialId, flags, aux0, aux1}}) so entities
 * share the terrain upload + BLAS path verbatim.
 */
public final class RtEntityCapture implements VertexConsumer {
    private static final int DEFAULT_VERTEX_CAPACITY = 1024;
    // Material ID metadata shared with world_common.slang.
    private static final int OWNER_HELD = 0x40000000;
    private static final int FORCE_OPAQUE = 0x20000000;
    private static final int SAMPLED_EMISSION = 0x10000000;
    private static final int TRACKED_ARM = 0x08000000;
    private static final int AVATAR_ARM = 0x01000000;
    private static final int HELD_ITEM_SLOT_SHIFT = 25;
    private static final int HELD_ITEM_SLOT_MASK = 3 << HELD_ITEM_SLOT_SHIFT;
    static final int MATERIAL_ID_MASK = 0x00ffffff;
    // Same magnitude as RtTerrain.QuadCapture.OFFSET (2e-4 blocks) — proven large enough to break a BVH
    // depth tie without a visible gap at terrain/entity scale.
    private static final float ORDER_OFFSET = 2.0e-4f;

    final FloatArrayList verts = new FloatArrayList(DEFAULT_VERTEX_CAPACITY * 3);   // 3 floats/vertex (capture-space position)
    final IntArrayList idx = new IntArrayList(indexCapacity(DEFAULT_VERTEX_CAPACITY)); // 3 indices/triangle
    final FloatArrayList uvList = new FloatArrayList(DEFAULT_VERTEX_CAPACITY * 2);  // 2 floats/vertex (entity-texture UV)
    final FloatArrayList prim = new FloatArrayList(primCapacity(DEFAULT_VERTEX_CAPACITY)); // 12 floats/triangle
    final RtGlint glint = new RtGlint();
    boolean hasGlint;
    boolean cameraOwnerHeldItem;
    int heldItemSlot;
    private final int[] vrHandStart = new int[2];
    private final int[] vrHandEnd = new int[2];
    // One classification per triangle in capture order. The upload path repacks indices + primitive
    // records into fixed {opaque, any-hit} BLAS geometries while positions/UVs stay shared. Keeping
    // capture order here preserves glow meshes, parity checks and motion topology.
    final IntArrayList alphaBuckets = new IntArrayList(indexCapacity(DEFAULT_VERTEX_CAPACITY) / 3);
    private final IntArrayList packedIdx = new IntArrayList(indexCapacity(DEFAULT_VERTEX_CAPACITY));
    private final FloatArrayList packedPrim = new FloatArrayList(primCapacity(DEFAULT_VERTEX_CAPACITY));
    private final IntArrayList packedEmissiveSamples = new IntArrayList();
    private final FloatArrayList emittedPowerScales = new FloatArrayList();
    private final BitSet trianglesWithFootprints = new BitSet();
    final FloatArrayList emissionFootprints = new FloatArrayList();
    static final int EMISSION_FOOTPRINT_FLOATS = 20;
    private final int[] packedBucketTris = new int[RtAccel.ENTITY_BUCKETS];

    // Bindless texture slot for the geometry currently being submitted (set by the collector per
    // submitModel, so body + feature layers get their own texture). Stored per-prim in tint.w;
    // the hit shader samples entityAlbedoTex[texSlot].
    int currentTexSlot;
    // Canonical MaterialHeader ID for this submission. Entity, block-entity and block-atlas geometry all
    // use the same table; albedo remains a separate bindless slot in tint.w.
    int currentMaterialId;
    // Conservative default: unknown submissions retain alpha testing instead of incorrectly becoming
    // opaque. RtEntityCollector assigns this from the RenderPipeline before every known submission.
    int currentAlphaBucket = RtAccel.ENTITY_BUCKET_ANY_HIT;
    // Decal-stacking rank for the current submission (0 = no offset). Set by the collector from
    // SubmitNodeCollector#order(int) — see emitQuad's coincident-layer push.
    int currentOrder;
    // When a model textures from an atlas sprite (block entities: chests/signs/beds via a Material),
    // its ModelPart UVs are 0..1 in a virtual texture and must be remapped into the sprite's atlas
    // region — the work vanilla's sprite-coordinate-expander VertexConsumer does, which we bypass.
    // Off for full-texture models (mobs, sprite == null) and for baked quads (already atlas-space).
    private boolean uvRemap;
    private float uvU0, uvV0, uvDU, uvDV;

    private int n; // quad vertex accumulator (0..3)
    private final float[] qx = new float[4], qy = new float[4], qz = new float[4];
    private final float[] qu = new float[4], qv = new float[4];
    private final float[] qnx = new float[4], qny = new float[4], qnz = new float[4];
    private final int[] qcol = new int[4];
    private final Vector3f scratch = new Vector3f(); // baked-quad position transform scratch

    /** Clear all accumulators for a fresh entity capture. */
    public void reset() {
        reset(0);
    }

    /** Clear and pre-size for a known previous topology to avoid add() growth during capture. */
    public void reset(int expectedVertices) {
        verts.clear();
        idx.clear();
        uvList.clear();
        prim.clear();
        alphaBuckets.clear();
        packedIdx.clear();
        packedPrim.clear();
        emittedPowerScales.clear();
        trianglesWithFootprints.clear();
        emissionFootprints.clear();
        ensureVertexCapacity(expectedVertices);
        n = 0;
        currentTexSlot = 0;
        currentMaterialId = 0;
        currentAlphaBucket = RtAccel.ENTITY_BUCKET_ANY_HIT;
        currentOrder = 0;
        uvRemap = false;
        glint.end();
        hasGlint = false;
        cameraOwnerHeldItem = false;
        heldItemSlot = 0;
        java.util.Arrays.fill(vrHandEnd, 0);
    }

    private void ensureVertexCapacity(int vertexCount) {
        if (vertexCount <= 0) {
            return;
        }
        verts.ensureCapacity(vertexCount * 3);
        idx.ensureCapacity(indexCapacity(vertexCount));
        uvList.ensureCapacity(vertexCount * 2);
        prim.ensureCapacity(primCapacity(vertexCount));
        alphaBuckets.ensureCapacity(indexCapacity(vertexCount) / 3);
        packedIdx.ensureCapacity(indexCapacity(vertexCount));
        packedPrim.ensureCapacity(primCapacity(vertexCount));
    }

    /** Reserve room for an upcoming direct-model submission without changing any logical sizes. */
    void ensureAdditionalVertexCapacity(int additionalVertices) {
        if (additionalVertices > 0) {
            ensureVertexCapacity(verts.size() / 3 + additionalVertices);
        }
    }

    private static int indexCapacity(int vertexCount) {
        int quadCount = (vertexCount + 3) / 4;
        return quadCount * 6;
    }

    private static int primCapacity(int vertexCount) {
        int quadCount = (vertexCount + 3) / 4;
        return quadCount * 24;
    }

    /** Remap subsequent {@link #addVertex} (ModelPart) UVs from 0..1 into a sprite's atlas region. */
    public void setUvRemap(float u0, float v0, float u1, float v1) {
        uvRemap = true;
        uvU0 = u0;
        uvV0 = v0;
        uvDU = u1 - u0;
        uvDV = v1 - v0;
    }

    /** Use ModelPart UVs as-is (full-texture models). */
    public void clearUvRemap() {
        uvRemap = false;
    }

    /** Copy the per-submission material/UV state into a second capture used by the parity harness. */
    void copySubmissionStateTo(RtEntityCapture target) {
        target.currentTexSlot = currentTexSlot;
        target.currentMaterialId = currentMaterialId;
        target.currentAlphaBucket = currentAlphaBucket;
        target.cameraOwnerHeldItem = cameraOwnerHeldItem;
        target.heldItemSlot = heldItemSlot;
        target.currentOrder = currentOrder;
        target.uvRemap = uvRemap;
        target.uvU0 = uvU0;
        target.uvV0 = uvV0;
        target.uvDU = uvDU;
        target.uvDV = uvDV;
    }

    /**
     * Require one submission appended to this capture to exactly match a standalone reference capture.
     * Float comparison uses raw bits because the entity cache hashes raw bits; numeric deltas are included
     * only to localize failures and never relax the pass criterion.
     */
    void assertSubmissionBitwiseIdentical(int vertStart, int idxStart, int uvStart, int primStart,
                                          RtEntityCapture reference, String label) {
        if (n != 0 || reference.n != 0) {
            throw new IllegalStateException(label + " left an incomplete quad: actual=" + n
                    + ", reference=" + reference.n);
        }
        assertFloatRange("positions", verts.elements(), vertStart, verts.size() - vertStart,
                reference.verts.elements(), reference.verts.size(), label);
        assertIndexRange(idx.elements(), idxStart, idx.size() - idxStart,
                reference.idx.elements(), reference.idx.size(), vertStart / 3, label);
        assertFloatRange("uvs", uvList.elements(), uvStart, uvList.size() - uvStart,
                reference.uvList.elements(), reference.uvList.size(), label);
        assertFloatRange("primitives", prim.elements(), primStart, prim.size() - primStart,
                reference.prim.elements(), reference.prim.size(), label);
        int triangleStart = idxStart / 3;
        int triangleCount = (idx.size() - idxStart) / 3;
        if (triangleCount != reference.alphaBuckets.size()) {
            throw new IllegalStateException(label + " alpha bucket size mismatch: actual=" + triangleCount
                    + ", reference=" + reference.alphaBuckets.size());
        }
        for (int i = 0; i < triangleCount; i++) {
            int actual = alphaBuckets.getInt(triangleStart + i);
            int expected = reference.alphaBuckets.getInt(i);
            if (actual != expected) {
                throw new IllegalStateException(label + " alpha bucket[" + i + "] mismatch: actual="
                        + actual + ", reference=" + expected);
            }
        }
    }

    private static void assertFloatRange(String component, float[] actual, int actualStart, int actualSize,
                                         float[] reference, int referenceSize, String label) {
        if (actualSize != referenceSize) {
            throw new IllegalStateException(label + " " + component + " size mismatch: actual="
                    + actualSize + ", reference=" + referenceSize);
        }
        for (int i = 0; i < actualSize; i++) {
            float a = actual[actualStart + i];
            float b = reference[i];
            int ab = Float.floatToRawIntBits(a);
            int bb = Float.floatToRawIntBits(b);
            if (ab != bb) {
                throw new IllegalStateException(label + " " + component + '[' + i + "] mismatch: actual="
                        + a + " (0x" + Integer.toHexString(ab) + "), reference=" + b + " (0x"
                        + Integer.toHexString(bb) + "), delta=" + (a - b));
            }
        }
    }

    private static void assertIndexRange(int[] actual, int actualStart, int actualSize,
                                         int[] reference, int referenceSize, int referenceBaseVertex,
                                         String label) {
        if (actualSize != referenceSize) {
            throw new IllegalStateException(label + " indices size mismatch: actual="
                    + actualSize + ", reference=" + referenceSize);
        }
        for (int i = 0; i < actualSize; i++) {
            int expected = reference[i] + referenceBaseVertex;
            if (actual[actualStart + i] != expected) {
                throw new IllegalStateException(label + " indices[" + i + "] mismatch: actual="
                        + actual[actualStart + i] + ", reference=" + expected
                        + " (local " + reference[i] + ")");
            }
        }
    }

    public boolean isEmpty() {
        return idx.isEmpty();
    }

    /**
     * Repack triangles into the fixed entity BLAS geometry order. PrimitiveIndex restarts at zero for
     * each Vulkan geometry, so the returned counts also define the triangle bases written to EntityGeom.
     */
    PackedGeometry packGeometry() {
        return packGeometry(false);
    }

    void markTrackedArmPrimitives(int firstPrimitiveLane) {
        for (int lane = firstPrimitiveLane + 8; lane < prim.size(); lane += 12) {
            int material = Float.floatToRawIntBits(prim.getFloat(lane));
            prim.set(lane, Float.intBitsToFloat((material & ~HELD_ITEM_SLOT_MASK) | TRACKED_ARM));
        }
    }

    void beginVrContactHand(boolean mainHand) {
        vrHandStart[mainHand ? 0 : 1] = verts.size();
    }

    void endVrContactHand(boolean mainHand) {
        vrHandEnd[mainHand ? 0 : 1] = verts.size();
    }

    void writeVrContactBounds(int hand, float x, float y, float z, Vector4f min, Vector4f max) {
        int start = vrHandStart[hand];
        int end = vrHandEnd[hand];
        if (start >= end) return;
        float[] vertices = verts.elements();
        float minX = vertices[start];
        float minY = vertices[start + 1];
        float minZ = vertices[start + 2];
        float maxX = minX;
        float maxY = minY;
        float maxZ = minZ;
        for (int i = start + 3; i < end; i += 3) {
            minX = Math.min(minX, vertices[i]);
            minY = Math.min(minY, vertices[i + 1]);
            minZ = Math.min(minZ, vertices[i + 2]);
            maxX = Math.max(maxX, vertices[i]);
            maxY = Math.max(maxY, vertices[i + 1]);
            maxZ = Math.max(maxZ, vertices[i + 2]);
        }
        min.set(minX + x, minY + y, minZ + z, 1f);
        max.set(maxX + x, maxY + y, maxZ + z, 1f);
        if (!min.isFinite() || !max.isFinite()) {
            min.zero();
            max.zero();
        }
    }

    void markAvatarArmPrimitives(int firstPrimitiveLane) {
        for (int lane = firstPrimitiveLane + 8; lane < prim.size(); lane += 12) {
            int triangle = lane / 12;
            int material = Float.floatToRawIntBits(prim.getFloat(lane)) | AVATAR_ARM;
            // Visibility policy runs in any-hit even for normally opaque armor.
            if (alphaBuckets.getInt(triangle) == RtAccel.ENTITY_BUCKET_OPAQUE) {
                material |= FORCE_OPAQUE;
                alphaBuckets.set(triangle, RtAccel.ENTITY_BUCKET_ANY_HIT);
            }
            prim.set(lane, Float.intBitsToFloat(material));
        }
    }

    void scaleEmittedPower(int firstTriangle, float scale) {
        int triangles = idx.size() / 3;
        emittedPowerScales.size(triangles);
        java.util.Arrays.fill(emittedPowerScales.elements(), firstTriangle, triangles, scale);
    }

    void addEmissionFootprints(int firstTriangle, FloatArrayList footprints, float scale) {
        trianglesWithFootprints.set(firstTriangle, idx.size() / 3);
        int start = emissionFootprints.size();
        emissionFootprints.addElements(start, footprints.elements(), 0, footprints.size());
        float[] data = emissionFootprints.elements();
        for (int i = start; i < emissionFootprints.size(); i += EMISSION_FOOTPRINT_FLOATS) {
            data[i + 16] *= scale;
            data[i + 17] *= scale;
            data[i + 18] *= scale;
        }
    }

    PackedGeometry packGeometry(boolean sampleEmission) {
        int triangleCount = idx.size() / 3;
        if (alphaBuckets.size() != triangleCount || prim.size() != triangleCount * 12) {
            throw new IllegalStateException("Malformed entity capture: triangles=" + triangleCount
                    + ", alphaBuckets=" + alphaBuckets.size() + ", primFloats=" + prim.size());
        }
        packedIdx.clear();
        packedPrim.clear();
        packedEmissiveSamples.clear();
        java.util.Arrays.fill(packedBucketTris, 0);
        packedIdx.ensureCapacity(idx.size());
        packedPrim.ensureCapacity(prim.size());
        int[] indices = idx.elements();
        float[] primitives = prim.elements();
        for (int bucket = 0; bucket < RtAccel.ENTITY_BUCKETS; bucket++) {
            for (int tri = 0; tri < triangleCount; tri++) {
                if (alphaBuckets.getInt(tri) != bucket) {
                    continue;
                }
                int indexBase = tri * 3;
                packedIdx.add(indices[indexBase]);
                packedIdx.add(indices[indexBase + 1]);
                packedIdx.add(indices[indexBase + 2]);
                int primBase = tri * 12;
                int packedPrimBase = packedPrim.size();
                for (int lane = 0; lane < 12; lane++) {
                    packedPrim.add(primitives[primBase + lane]);
                }
                if (sampleEmission) {
                    int material = Float.floatToRawIntBits(primitives[primBase + 8]);
                    if ((material & TRACKED_ARM) == 0
                            && RtMaterialRegistry.INSTANCE.canSampleEmission(material & MATERIAL_ID_MASK,
                            primitives[primBase + 3])) {
                        if (!trianglesWithFootprints.get(tri)) {
                            float scale = tri < emittedPowerScales.size() ? emittedPowerScales.getFloat(tri) : 0.0f;
                            packedEmissiveSamples.add(packedIdx.size() / 3 - 1);
                            packedEmissiveSamples.add(Float.floatToRawIntBits(scale > 0.0f ? scale : 1.0f));
                        }
                        packedPrim.set(packedPrimBase + 8, Float.intBitsToFloat(material | SAMPLED_EMISSION));
                    }
                }
                packedBucketTris[bucket]++;
            }
        }
        if (packedIdx.size() != idx.size() || packedPrim.size() != prim.size()) {
            throw new IllegalStateException("Entity capture contains an invalid alpha bucket");
        }
        return new PackedGeometry(packedIdx, packedPrim, packedBucketTris, packedEmissiveSamples);
    }

    record PackedGeometry(IntArrayList indices, FloatArrayList primitives, int[] bucketTris,
                          IntArrayList emissiveSamples) {
        int[] copyBucketTris() {
            return bucketTris.clone();
        }
    }

    @Override
    public void addVertex(float x, float y, float z, int color, float u, float v,
                          int overlay, int light, float nx, float ny, float nz) {
        if (uvRemap) { // ModelPart 0..1 UV → sprite's atlas region (block-entity Material sprites)
            u = uvU0 + u * uvDU;
            v = uvV0 + v * uvDV;
        }
        qx[n] = x; qy[n] = y; qz[n] = z;
        qu[n] = u; qv[n] = v;
        qnx[n] = nx; qny[n] = ny; qnz[n] = nz;
        qcol[n] = color;
        if (++n == 4) {
            emitQuad(0f);
            n = 0;
        }
    }

    /**
     * Capture a {@link BakedQuad} (held/dropped items via {@code submitItem}, falling blocks via {@code
     * submitBlockModel}) — its 4 positions transformed by {@code pose}, atlas UV from {@code packedUV},
     * a flat {@code color} tint. These quads carry no authored normal, so emitQuad computes a geometric
     * one. The collector selects their atlas slot and the world material for the available block state.
     */
    public void addBakedQuad(Matrix4f pose, BakedQuad quad, int color, float emission) {
        for (int i = 0; i < 4; i++) {
            Vector3fc p = quad.position(i);
            pose.transformPosition(p.x(), p.y(), p.z(), scratch);
            long uv = quad.packedUV(i);
            qx[n] = scratch.x; qy[n] = scratch.y; qz[n] = scratch.z;
            qu[n] = Float.intBitsToFloat((int) (uv >>> 32));
            qv[n] = Float.intBitsToFloat((int) uv);
            qnx[n] = 0f; qny[n] = 0f; qnz[n] = 0f; // no authored normal → emitQuad falls back to geometric
            qcol[n] = color;
            if (++n == 4) {
                emitQuad(emission);
                n = 0;
            }
        }
    }

    private void emitQuad(float emission) {
        appendQuad(qx, qy, qz, null, qu, qv, qnx[0], qny[0], qnz[0], qcol[0], false, emission);
    }

    /**
     * Append one already-transformed model quad without routing its four vertices through the
     * {@link VertexConsumer} accumulator. The direct cuboid path supplies the same polygon order,
     * authored normal, UVs and flat submission colour as {@code ModelPart.Cube.compile}.
     */
    void addDirectQuad(float[] x, float[] y, float[] z, float[] u, float[] v,
                       float nx, float ny, float nz, int color) {
        addDirectQuad(x, y, z, u, v, nx, ny, nz, color, 0f);
    }

    /** Append a direct quad with an explicit per-primitive emission strength. */
    void addDirectQuad(float[] x, float[] y, float[] z, float[] u, float[] v,
                       float nx, float ny, float nz, int color, float emission) {
        appendQuad(x, y, z, null, u, v, nx, ny, nz, color, uvRemap, emission);
    }

    /** Fail fast before a later submission can accidentally complete a malformed custom-geometry quad. */
    void requireCompleteQuads(String label) {
        if (n != 0) {
            int incomplete = n;
            n = 0;
            throw new IllegalStateException(label + " left an incomplete quad (" + incomplete + " vertices)");
        }
    }

    /** Append a face whose positions reference a transformed eight-corner cube template. */
    void addIndexedDirectQuad(float[] x, float[] y, float[] z, int[] corners, float[] u, float[] v,
                              float nx, float ny, float nz, int color) {
        appendQuad(x, y, z, corners, u, v, nx, ny, nz, color, uvRemap, 0f);
    }

    private void appendQuad(float[] x, float[] y, float[] z, int[] corners, float[] u, float[] v,
                            float nx, float ny, float nz, int color, boolean remapUv, float emission) {
        // Authored model normal (pose-transformed by compile); planar quad, so vertex 0's normal is the
        // face normal. Baked quads (items/blocks) pass no normal → fall back to a geometric one from the
        // quad edges. The closest-hit flips it toward the viewer, as for terrain. Computed BEFORE the
        // positions are staged so a same-order offset (below) can push along it.
        float len = (float) Math.sqrt(nx * nx + ny * ny + nz * nz);
        if (len <= 1.0e-6f) {
            int p0 = positionIndex(corners, 0);
            int p1 = positionIndex(corners, 1);
            int p2 = positionIndex(corners, 2);
            float ex1 = x[p1] - x[p0], ey1 = y[p1] - y[p0], ez1 = z[p1] - z[p0];
            float ex2 = x[p2] - x[p0], ey2 = y[p2] - y[p0], ez2 = z[p2] - z[p0];
            nx = ey1 * ez2 - ez1 * ey2;
            ny = ez1 * ex2 - ex1 * ez2;
            nz = ex1 * ey2 - ey1 * ex2;
            len = (float) Math.sqrt(nx * nx + ny * ny + nz * nz);
        }
        if (len > 1.0e-6f) {
            nx /= len;
            ny /= len;
            nz /= len;
        }
        // Stacked decal layers (banner/shield patterns: base cloth + per-pattern cutout layers, all the
        // SAME coplanar mesh submitted repeatedly via SubmitNodeCollector#order) tie exactly in the BVH —
        // push each later layer outward along the face normal by rank, same fix as terrain's coincident
        // grass-overlay resolution (RtTerrain.QuadCapture), so any-hit cutout lets the ray fall through a
        // discarded pattern texel to the layer behind instead of a random BVH pick.
        boolean offset = currentOrder != 0 && len > 1.0e-6f;
        float off = offset ? ORDER_OFFSET * currentOrder : 0f;

        int base = verts.size() / 3;
        for (int i = 0; i < 4; i++) {
            int p = positionIndex(corners, i);
            verts.add(offset ? x[p] + nx * off : x[p]);
            verts.add(offset ? y[p] + ny * off : y[p]);
            verts.add(offset ? z[p] + nz * off : z[p]);
            uvList.add(remapUv ? uvU0 + u[i] * uvDU : u[i]);
            uvList.add(remapUv ? uvV0 + v[i] * uvDV : v[i]);
        }
        idx.add(base);
        idx.add(base + 1);
        idx.add(base + 2);
        idx.add(base);
        idx.add(base + 2);
        idx.add(base + 3);
        // Vertex colour as a flat per-prim tint (ARGB → rgb). White (-1) for most models → grey when lit.
        int c = color;
        float tr = ((c >> 16) & 0xFF) * (1f / 255f);
        float tg = ((c >> 8) & 0xFF) * (1f / 255f);
        float tb = (c & 0xFF) * (1f / 255f);
        boolean glintQuad = glint.active();
        if (glintQuad) {
            glint.captureQuad(x, y, z, corners, u, v, nx, ny, nz);
            hasGlint = true;
        }
        int material = glintQuad ? currentMaterialId | RtGlint.PRIMITIVE_BIT : currentMaterialId;
        material |= heldItemSlot << HELD_ITEM_SLOT_SHIFT;
        int alphaBucket = currentAlphaBucket;
        if (cameraOwnerHeldItem) {
            // The any-hit shader filters this geometry from hand reflections while retaining the
            // original opacity behavior for ordinary scene rays.
            material |= OWNER_HELD;
            if (alphaBucket == RtAccel.ENTITY_BUCKET_OPAQUE) material |= FORCE_OPAQUE;
            alphaBucket = RtAccel.ENTITY_BUCKET_ANY_HIT;
        }
        for (int t = 0; t < 2; t++) { // one {normal+emission, tint, mat} record per triangle
            prim.add(nx);
            prim.add(ny);
            prim.add(nz);
            prim.add(emission);
            prim.add(tr);
            prim.add(tg);
            prim.add(tb);
            prim.add((float) currentTexSlot); // tint.w = bindless texture slot
            prim.add(Float.intBitsToFloat(material));
            prim.add(glintQuad ? glint.packedUv(0) : 0f);
            prim.add(glintQuad ? glint.packedUv(t + 1) : 0f);
            prim.add(glintQuad ? glint.packedUv(t + 2) : 0f);
            alphaBuckets.add(alphaBucket);
        }
    }

    private static int positionIndex(int[] corners, int vertex) {
        return corners == null ? vertex : corners[vertex];
    }

    // Unused VertexConsumer surface — ModelPart.Cube.compile only calls the bulk addVertex above.
    @Override public VertexConsumer addVertex(float x, float y, float z) { return this; }
    @Override public VertexConsumer setColor(int r, int g, int b, int a) { return this; }
    @Override public VertexConsumer setColor(int color) { return this; }
    @Override public VertexConsumer setUv(float u, float v) { return this; }
    @Override public VertexConsumer setUv1(int u, int v) { return this; }
    @Override public VertexConsumer setUv2(int u, int v) { return this; }
    @Override public VertexConsumer setNormal(float x, float y, float z) { return this; }
    @Override public VertexConsumer setLineWidth(float width) { return this; }
}
