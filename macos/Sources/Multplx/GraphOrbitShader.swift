/// Runtime compilation keeps the command-line SwiftPM build independent of
/// Xcode's optional Metal compiler. Flat never compiles or loads this shader.
enum GraphOrbitShader {
    static let source = """
        #include <metal_stdlib>
        using namespace metal;
        struct Vertex { float3 p; float3 n; float2 uv; float id; float kind; };
        struct Uniforms { float4 orientation, frame, view, options; };
        struct Out {
            float4 pos [[position]];
            float3 normal;
            float2 uv;
            float id [[flat]];
            float kind [[flat]];
        };
        float3 rotatePoint(float3 v, float4 q) { return v+2*cross(q.xyz,cross(q.xyz,v)+q.w*v); }
        vertex Out mesh(uint idx [[vertex_id]], constant Uniforms& camera [[buffer(0)]],
                        device const Vertex* verts [[buffer(1)]]) {
            Vertex v = verts[idx];
            float3 p = rotatePoint(v.p,camera.orientation);
            float w = 1.0-p.z/camera.view.x;
            float2 point = 2.0*(camera.frame.zw*w+p.xy*camera.view.y)/camera.frame.xy;
            float depth = 0.4-0.6*p.z/camera.view.x;
            // Keep dense connections behind text while preserving their projection.
            if (v.kind==1 && camera.options.z>7) depth=0.58*w+0.42*depth;
            return {float4(point,depth,w), rotatePoint(v.n,camera.orientation), v.uv, v.id, v.kind};
        }
        fragment half4 surface(Out in [[stage_in]], constant Uniforms& camera [[buffer(0)]],
                               constant int* branches [[buffer(1)]], texture2d_array<half> cards [[texture(0)]]) {
            constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);
            float light = 0.5+0.5*dot(normalize(in.normal),normalize(float3(-0.34,0.8,0.44)));
            int idx = int(in.id+0.5);
            bool dark = camera.options.w > 0;
            bool dense = camera.options.z > 7;
            int focus = int(camera.options.x>=0 ? camera.options.x : camera.options.y);
            bool highlighted = camera.options.x==in.id || camera.options.y==in.id;
            bool family = focus>0 && (branches[focus]==branches[idx] || idx==0);
            float tint;
            if (in.kind==0) {
                tint = cards.sample(s,in.uv,uint(idx)).r + (highlighted ? (dark ? 0.04 : -0.04) : 0);
            } else {
                if (in.kind==1) tint = highlighted || family ? 0.91 : (dense ? 0.19+light*0.21 : 0.26+light*0.35);
                else if (in.kind==2) tint = 0.078+0.26*light;
                else tint = highlighted ? 0.98 : 0.24+light*(idx==0 ? 0.55 : 0.28);
                if (!dark) tint = 1-tint;
            }
            if (dense && focus>0 && !family) tint=mix(dark ? 0.104 : 0.98,tint,0.34);
            return half4(half3(tint),1.0);
        }
        vertex float4 background(uint i [[vertex_id]]) {
            return float4(float2(i==1?3:-1,i==2?3:-1),0.98,1);
        }
        fragment half4 paper(float4 pt [[position]], constant Uniforms& camera [[buffer(0)]]) {
            float2 p=pt.xy/camera.view.z;
            float2 rel=p/camera.frame.xy;
            float2 g=fmod(p,23.0)-10.0;
            float grid=(1-smoothstep(0.65,1.3,length(g))) * smoothstep(0.0,0.18,min(rel.y,1-rel.y));
            float falloff=max(0.0,1-length(rel-float2(.52,.4))*1.65);
            float color=camera.options.w>0 ? 0.091+0.04*falloff+grid*0.085 : 0.967+0.03*falloff-grid*0.10;
            return half4(half3(color),1.0);
        }
        """
}
