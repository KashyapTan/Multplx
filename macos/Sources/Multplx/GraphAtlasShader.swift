/// Runtime compilation keeps the command-line build independent of Xcode's
/// optional Metal compiler. The shader is loaded only on entering Atlas.
enum GraphAtlasShader {
    static let source = """
        #include <metal_stdlib>
        using namespace metal;
        struct Sprite {float4 rect,params,data;};
        struct Uniforms {float4 orientation,frame,view,options;};
        struct Out {
            float4 pos [[position]];
            float2 uv;
            float2 halfSize [[flat]];
            float4 params [[flat]];
            float4 data [[flat]];
        };
        vertex Out mesh(uint idx [[vertex_id]],uint id [[instance_id]],constant Uniforms& u [[buffer(0)]],device const Sprite* sprites [[buffer(1)]]) {
            Sprite item=sprites[id];
            float2 uv=float2((idx==1||idx==2||idx==4)?1:-1,(idx==2||idx==4||idx==5)?1:-1);
            float2 p=uv*item.rect.zw;
            if(item.params.x==2) p=float2(dot(p,item.data.xy*float2(1,-1)),dot(p,item.data.yx));
            float2 xy=((item.rect.xy+p)*2/u.frame.xy-1)*float2(1,-1);
            return {float4(xy,0,1),uv,item.rect.zw,item.params,item.data};
        }
        float2 randomPair(float2 p) {
            float3 t=fract(p.xyx*float3(.1031,.103,.0973));
            t+=dot(t,t.yzx+33.33);
            return fract((t.xx+t.yz)*t.zy);
        }
        float stars(float2 p,float size) {
            float2 cell=floor(p/size);
            float2 seed=randomPair(cell);
            float z=randomPair(cell.yx+23.73).x;
            float2 dp=(fract(p/size)-seed*0.90-0.05)*size;
            float d=dot(dp,dp);
            float bright=pow(z,4.0);
            return (0.08+bright*.48)*exp2(-d/(.17+bright*.38))+.04*bright*exp2(-d/6);
        }
        inline half4 sky(float4 pt, constant Uniforms& u) {
            float2 p=pt.xy/u.view.z;
            float2 q=p-u.frame.xy/2;
            float4 rot=u.orientation;
            float3 v=float3(0,0,1);
            float3 dir=v+2*cross(rot.xyz,cross(rot.xyz,v)-rot.w*v);
            float2 drift=dir.xy*130-u.frame.zw*float2(1,-1)*.06;
            float2 x=q/u.frame.xy;
            float arc=(q.y+q.x*.28+68*sin(q.x*.005+drift.x*.01)+drift.y*.6);
            float band=exp2(-arc*arc/36000);
            float density=0.026*band*(.55+.45*sin(q.x*.006+.7*cos(q.y*.014)));
            float haze=.082+density+.024*exp2(-dot(x,x)*7);
            float dust=stars(q+drift,24.3)*.61+stars(q+drift*.48,14.7)*(.09+.32*band);
            float vignette=1-smoothstep(.40,.76,length(x))*.65;
            float value=(haze+dust)*vignette;
            if(u.options.w == 0) value=1.045-value*.80;
            return half4(half3(value),1);
        }
        fragment half4 surface(Out in [[stage_in]],constant Uniforms& cam [[buffer(0)]],texture2d_array<half> atlas [[texture(0)]]) {
            constexpr sampler s(coord::normalized,filter::linear,mip_filter::linear,address::clamp_to_edge);
            float2 p=in.uv*in.halfSize;
            float kind=in.params.x,ink=in.params.y,a=in.params.z,r=in.params.w;
            float pixel=1/cam.view.z;
            if(kind==1) {
                float d=length(p)-r;
                if(in.data.x>0)d=abs(d)-in.data.x*.5;
                a*=saturate(.5-d/pixel);
            } else if(kind==2) {
                a*=saturate(.5+(.5*r-abs(p.y))/pixel);
            } else if(kind==3) {
                float mag=length(in.uv);
                a*=exp2(-7*mag*mag)*(1-smoothstep(.75,1.0,mag));
            } else if(kind==4) {
                float2 coords=in.data.xy+(in.uv+1)*0.5*in.data.zw;
                half2 v=atlas.sample(s,coords/float2(240,80),uint(r)).rg;
                ink=ink==0 ? 0.085:float(v.r)/max(.00001,float(v.g));
                a*=v.g;
            } else if(kind==5) {
                // Restore the same sky beneath the type. A soft edge outside
                // the text leaves no box as links move through the label.
                float2 d=max(abs(p)-(in.halfSize-r-8),0.0);
                a*=1-smoothstep(8.0,8+r,length(d));
                return half4(sky(in.pos,cam).rgb,a);
            }
            if (cam.options.w == 0) ink = 1.04 - ink;
            return half4(half3(ink),a);
        }
        vertex float4 background(uint i [[vertex_id]]) {
            return float4(float2(i==1?3:-1,i==2?3:-1),0.98,1);
        }
        fragment half4 paper(float4 pt [[position]],constant Uniforms& u [[buffer(0)]]) {
            return sky(pt,u);
        }
        """
}
