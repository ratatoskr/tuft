// HDR for ImGui's D3D10/11/12 backends.

// Must come first, the SDK refuses d3d10_1.h after d3d10.h
#include <d3d10_1.h>

#include "imgui.h"
#include "imgui_impl_dx10.h"
#include "imgui_impl_dx11.h"
#include "imgui_impl_dx12.h"
#include "hdr.h"

#include <d3d10.h>
#include <d3d11.h>
#include <d3d12.h>
#include <d3dcompiler.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

namespace {

int mode = 0;
float sdr_white = 200.0f;
// Bumped on every change so stuff made for old settings gets rebuilt
unsigned generation = 1;

// ImGui's shaders, copied from its backends. Pixel ones end with our conversion
const char* ps_dx10_11 =
    "struct PS_INPUT { float4 pos : SV_POSITION; float4 col : COLOR0; float2 uv : TEXCOORD0; };"
    "sampler sampler0; Texture2D texture0; " TUFT_IMGUI_HDR_HLSL
    "float4 main(PS_INPUT input) : SV_Target {"
    "  return tuft_output(input.col * texture0.Sample(sampler0, input.uv)); }";
const char* ps_dx12 =
    "struct PS_INPUT { float4 pos : SV_POSITION; float4 col : COLOR0; float2 uv : TEXCOORD0; };"
    "SamplerState sampler0 : register(s0); Texture2D texture0 : register(t0); " TUFT_IMGUI_HDR_HLSL
    "float4 main(PS_INPUT input) : SV_Target {"
    "  return tuft_output(input.col * texture0.Sample(sampler0, input.uv)); }";
const char* vs_dx12 =
    "cbuffer vertexBuffer : register(b0) { float4x4 ProjectionMatrix; };"
    "struct VS_INPUT { float2 pos : POSITION; float4 col : COLOR0; float2 uv : TEXCOORD0; };"
    "struct PS_INPUT { float4 pos : SV_POSITION; float4 col : COLOR0; float2 uv : TEXCOORD0; };"
    "PS_INPUT main(VS_INPUT input) {"
    "  PS_INPUT output;"
    "  output.pos = mul(ProjectionMatrix, float4(input.pos.xy, 0.0f, 1.0f));"
    "  output.col = input.col;"
    "  output.uv = input.uv;"
    "  return output; }";

ID3DBlob* compile(const char* source, const char* target) {
    char mode_text[16], white_text[32];
    snprintf(mode_text, sizeof(mode_text), "%d", mode);
    snprintf(white_text, sizeof(white_text), "%.3f", (double)sdr_white);
    const D3D_SHADER_MACRO defines[] = {{"TUFT_MODE", mode_text}, {"TUFT_SDR_WHITE", white_text}, {nullptr, nullptr}};
    ID3DBlob* blob = nullptr;
    if (FAILED(D3DCompile(source, strlen(source), nullptr, defines, nullptr, "main", target, 0, 0, &blob, nullptr))) return nullptr;
    return blob;
}

template <typename T>
void release(T*& p) {
    if (p) p->Release();
    p = nullptr;
}

template <typename Device, typename Shader>
struct HdrShader {
    Device* device = nullptr;
    Shader* shader = nullptr;
    unsigned made_for = 0;

    template <typename Create>
    Shader* get(Device* d, Create create) {
        if (d != device || made_for != generation) {
            release(shader);
            device = d;
            made_for = generation;
            if (ID3DBlob* blob = compile(ps_dx10_11, "ps_4_0")) {
                create(d, blob, &shader);
                blob->Release();
            }
        }
        return shader;
    }
};

HdrShader<ID3D10Device, ID3D10PixelShader> dx10;
HdrShader<ID3D11Device, ID3D11PixelShader> dx11;

// D3D11 draws ImGui as SDR into a texture of its own, then converts the lot onto the game's frame in one
// pass. Blending's then done the way SDR does it, so see-through things look the same as out of the game
const char* vs_composite =
    "struct VS_OUT { float4 pos : SV_POSITION; float2 uv : TEXCOORD0; };"
    "VS_OUT main(uint id : SV_VertexID) {"
    "  VS_OUT o; o.uv = float2((id << 1) & 2, id & 2);"
    "  o.pos = float4(o.uv * float2(2, -2) + float2(-1, 1), 0, 1); return o; }";
// What's in the texture is premultiplied, from blending onto clear: unmultiply, convert, multiply again
const char* ps_composite =
    "Texture2D ui : register(t0); SamplerState s : register(s0); " TUFT_IMGUI_HDR_HLSL
    "float4 main(float4 pos : SV_POSITION, float2 uv : TEXCOORD0) : SV_Target {"
    "  float4 c = ui.Load(int3(pos.xy, 0));"
    "  if (c.a <= 0.0) return float4(0, 0, 0, 0);"
    "  float4 o = tuft_output(float4(c.rgb / c.a, 1.0));"
    "  return float4(o.rgb * c.a, c.a); }";

struct Dx11Composite {
    ID3D11Device* device = nullptr;
    unsigned made_for = 0;
    UINT width = 0, height = 0;
    ID3D11Texture2D* texture = nullptr;
    ID3D11RenderTargetView* rtv = nullptr;
    ID3D11ShaderResourceView* srv = nullptr;
    ID3D11VertexShader* vs = nullptr;
    ID3D11PixelShader* ps = nullptr;
    ID3D11BlendState* blend = nullptr;
    ID3D11RasterizerState* raster = nullptr;
    ID3D11DepthStencilState* depth = nullptr;

    void releaseTexture() {
        ::release(srv);
        ::release(rtv);
        ::release(texture);
        width = height = 0;
    }

    void release() {
        releaseTexture();
        ::release(vs);
        ::release(ps);
        ::release(blend);
        ::release(raster);
        ::release(depth);
        device = nullptr;
    }

    bool shaders(ID3D11Device* d) {
        if (d == device && made_for == generation && ps) return true;
        if (d != device) release();
        device = d;
        made_for = generation;
        ::release(ps);
        if (!vs) {
            ID3DBlob* blob = compile(vs_composite, "vs_4_0");
            if (!blob) return false;
            d->CreateVertexShader(blob->GetBufferPointer(), blob->GetBufferSize(), nullptr, &vs);
            blob->Release();
        }
        if (ID3DBlob* blob = compile(ps_composite, "ps_4_0")) {
            d->CreatePixelShader(blob->GetBufferPointer(), blob->GetBufferSize(), nullptr, &ps);
            blob->Release();
        }
        if (!blend) {
            D3D11_BLEND_DESC desc = {};
            D3D11_RENDER_TARGET_BLEND_DESC& rt = desc.RenderTarget[0];
            rt.BlendEnable = true;
            rt.SrcBlend = D3D11_BLEND_ONE;
            rt.DestBlend = D3D11_BLEND_INV_SRC_ALPHA;
            rt.BlendOp = D3D11_BLEND_OP_ADD;
            rt.SrcBlendAlpha = D3D11_BLEND_ONE;
            rt.DestBlendAlpha = D3D11_BLEND_INV_SRC_ALPHA;
            rt.BlendOpAlpha = D3D11_BLEND_OP_ADD;
            rt.RenderTargetWriteMask = D3D11_COLOR_WRITE_ENABLE_ALL;
            d->CreateBlendState(&desc, &blend);
        }
        if (!raster) {
            D3D11_RASTERIZER_DESC desc = {};
            desc.FillMode = D3D11_FILL_SOLID;
            desc.CullMode = D3D11_CULL_NONE;
            desc.DepthClipEnable = true;
            d->CreateRasterizerState(&desc, &raster);
        }
        if (!depth) {
            D3D11_DEPTH_STENCIL_DESC desc = {};
            d->CreateDepthStencilState(&desc, &depth);
        }
        return vs && ps && blend && raster && depth;
    }

    bool sized(UINT w, UINT h) {
        if (texture && w == width && h == height) return true;
        releaseTexture();
        D3D11_TEXTURE2D_DESC desc = {};
        desc.Width = w;
        desc.Height = h;
        desc.MipLevels = 1;
        desc.ArraySize = 1;
        desc.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
        desc.SampleDesc.Count = 1;
        desc.Usage = D3D11_USAGE_DEFAULT;
        desc.BindFlags = D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE;
        if (FAILED(device->CreateTexture2D(&desc, nullptr, &texture))) return false;
        if (FAILED(device->CreateRenderTargetView(texture, nullptr, &rtv)) || FAILED(device->CreateShaderResourceView(texture, nullptr, &srv))) {
            releaseTexture();
            return false;
        }
        width = w;
        height = h;
        return true;
    }
};

Dx11Composite dx11_composite;

// D3D10's the same, with the device in place of a context
struct Dx10Composite {
    ID3D10Device* device = nullptr;
    unsigned made_for = 0;
    UINT width = 0, height = 0;
    ID3D10Texture2D* texture = nullptr;
    ID3D10RenderTargetView* rtv = nullptr;
    ID3D10ShaderResourceView* srv = nullptr;
    ID3D10VertexShader* vs = nullptr;
    ID3D10PixelShader* ps = nullptr;
    ID3D10BlendState* blend = nullptr;
    ID3D10RasterizerState* raster = nullptr;
    ID3D10DepthStencilState* depth = nullptr;

    void releaseTexture() {
        ::release(srv);
        ::release(rtv);
        ::release(texture);
        width = height = 0;
    }

    void release() {
        releaseTexture();
        ::release(vs);
        ::release(ps);
        ::release(blend);
        ::release(raster);
        ::release(depth);
        device = nullptr;
    }

    bool shaders(ID3D10Device* d) {
        if (d == device && made_for == generation && ps) return true;
        if (d != device) release();
        device = d;
        made_for = generation;
        ::release(ps);
        if (!vs) {
            ID3DBlob* blob = compile(vs_composite, "vs_4_0");
            if (!blob) return false;
            d->CreateVertexShader(blob->GetBufferPointer(), blob->GetBufferSize(), &vs);
            blob->Release();
        }
        if (ID3DBlob* blob = compile(ps_composite, "ps_4_0")) {
            d->CreatePixelShader(blob->GetBufferPointer(), blob->GetBufferSize(), &ps);
            blob->Release();
        }
        if (!blend) {
            D3D10_BLEND_DESC desc = {};
            desc.BlendEnable[0] = true;
            desc.SrcBlend = D3D10_BLEND_ONE;
            desc.DestBlend = D3D10_BLEND_INV_SRC_ALPHA;
            desc.BlendOp = D3D10_BLEND_OP_ADD;
            desc.SrcBlendAlpha = D3D10_BLEND_ONE;
            desc.DestBlendAlpha = D3D10_BLEND_INV_SRC_ALPHA;
            desc.BlendOpAlpha = D3D10_BLEND_OP_ADD;
            desc.RenderTargetWriteMask[0] = D3D10_COLOR_WRITE_ENABLE_ALL;
            d->CreateBlendState(&desc, &blend);
        }
        if (!raster) {
            D3D10_RASTERIZER_DESC desc = {};
            desc.FillMode = D3D10_FILL_SOLID;
            desc.CullMode = D3D10_CULL_NONE;
            desc.DepthClipEnable = true;
            d->CreateRasterizerState(&desc, &raster);
        }
        if (!depth) {
            D3D10_DEPTH_STENCIL_DESC desc = {};
            d->CreateDepthStencilState(&desc, &depth);
        }
        return vs && ps && blend && raster && depth;
    }

    bool sized(UINT w, UINT h) {
        if (texture && w == width && h == height) return true;
        releaseTexture();
        D3D10_TEXTURE2D_DESC desc = {};
        desc.Width = w;
        desc.Height = h;
        desc.MipLevels = 1;
        desc.ArraySize = 1;
        desc.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
        desc.SampleDesc.Count = 1;
        desc.Usage = D3D10_USAGE_DEFAULT;
        desc.BindFlags = D3D10_BIND_RENDER_TARGET | D3D10_BIND_SHADER_RESOURCE;
        if (FAILED(device->CreateTexture2D(&desc, nullptr, &texture))) return false;
        if (FAILED(device->CreateRenderTargetView(texture, nullptr, &rtv)) || FAILED(device->CreateShaderResourceView(texture, nullptr, &srv))) {
            releaseTexture();
            return false;
        }
        width = w;
        height = h;
        return true;
    }
};

Dx10Composite dx10_composite;

void targetSize(ID3D10RenderTargetView* target, UINT* w, UINT* h) {
    ID3D10Resource* resource = nullptr;
    target->GetResource(&resource);
    *w = *h = 0;
    ID3D10Texture2D* texture = nullptr;
    if (resource && SUCCEEDED(resource->QueryInterface(IID_PPV_ARGS(&texture)))) {
        D3D10_TEXTURE2D_DESC desc;
        texture->GetDesc(&desc);
        *w = desc.Width;
        *h = desc.Height;
        texture->Release();
    }
    if (resource) resource->Release();
}

void targetSize(ID3D11RenderTargetView* target, UINT* w, UINT* h) {
    ID3D11Resource* resource = nullptr;
    target->GetResource(&resource);
    *w = *h = 0;
    ID3D11Texture2D* texture = nullptr;
    if (resource && SUCCEEDED(resource->QueryInterface(IID_PPV_ARGS(&texture)))) {
        D3D11_TEXTURE2D_DESC desc;
        texture->GetDesc(&desc);
        *w = desc.Width;
        *h = desc.Height;
        texture->Release();
    }
    if (resource) resource->Release();
}

// ImGui's D3D12 pipeline in the game's format with the HDR pixel shader
struct Dx12 {
    ID3D12Device* device = nullptr;
    DXGI_FORMAT format = DXGI_FORMAT_UNKNOWN;
    unsigned made_for = 0;
    ID3D12RootSignature* root = nullptr;
    ID3D12PipelineState* pso = nullptr;

    void release() {
        ::release(pso);
        ::release(root);
        device = nullptr;
    }

    bool make(ID3D12Device* d, DXGI_FORMAT f) {
        release();
        device = d;
        format = f;
        made_for = generation;

        D3D12_DESCRIPTOR_RANGE range = {};
        range.RangeType = D3D12_DESCRIPTOR_RANGE_TYPE_SRV;
        range.NumDescriptors = 1;
        D3D12_ROOT_PARAMETER params[2] = {};
        params[0].ParameterType = D3D12_ROOT_PARAMETER_TYPE_32BIT_CONSTANTS;
        params[0].Constants.Num32BitValues = 16;
        params[0].ShaderVisibility = D3D12_SHADER_VISIBILITY_VERTEX;
        params[1].ParameterType = D3D12_ROOT_PARAMETER_TYPE_DESCRIPTOR_TABLE;
        params[1].DescriptorTable.NumDescriptorRanges = 1;
        params[1].DescriptorTable.pDescriptorRanges = &range;
        params[1].ShaderVisibility = D3D12_SHADER_VISIBILITY_PIXEL;
        D3D12_STATIC_SAMPLER_DESC sampler = {};
        sampler.Filter = D3D12_FILTER_MIN_MAG_MIP_LINEAR;
        sampler.AddressU = sampler.AddressV = sampler.AddressW = D3D12_TEXTURE_ADDRESS_MODE_CLAMP;
        sampler.ComparisonFunc = D3D12_COMPARISON_FUNC_ALWAYS;
        sampler.BorderColor = D3D12_STATIC_BORDER_COLOR_TRANSPARENT_BLACK;
        sampler.MaxLOD = D3D12_FLOAT32_MAX;
        sampler.ShaderVisibility = D3D12_SHADER_VISIBILITY_PIXEL;
        D3D12_ROOT_SIGNATURE_DESC root_desc = {};
        root_desc.NumParameters = 2;
        root_desc.pParameters = params;
        root_desc.NumStaticSamplers = 1;
        root_desc.pStaticSamplers = &sampler;
        root_desc.Flags = D3D12_ROOT_SIGNATURE_FLAG_ALLOW_INPUT_ASSEMBLER_INPUT_LAYOUT | D3D12_ROOT_SIGNATURE_FLAG_DENY_HULL_SHADER_ROOT_ACCESS |
                          D3D12_ROOT_SIGNATURE_FLAG_DENY_DOMAIN_SHADER_ROOT_ACCESS | D3D12_ROOT_SIGNATURE_FLAG_DENY_GEOMETRY_SHADER_ROOT_ACCESS;
        ID3DBlob* blob = nullptr;
        if (FAILED(tuft_lazy_D3D12SerializeRootSignature()(&root_desc, D3D_ROOT_SIGNATURE_VERSION_1, &blob, nullptr))) return false;
        HRESULT hr = d->CreateRootSignature(0, blob->GetBufferPointer(), blob->GetBufferSize(), IID_PPV_ARGS(&root));
        blob->Release();
        if (FAILED(hr)) return false;

        ID3DBlob* vs = compile(vs_dx12, "vs_5_0");
        ID3DBlob* ps = compile(ps_dx12, "ps_5_0");
        if (vs && ps) {
            const D3D12_INPUT_ELEMENT_DESC layout[] = {
                {"POSITION", 0, DXGI_FORMAT_R32G32_FLOAT, 0, (UINT)offsetof(ImDrawVert, pos), D3D12_INPUT_CLASSIFICATION_PER_VERTEX_DATA, 0},
                {"TEXCOORD", 0, DXGI_FORMAT_R32G32_FLOAT, 0, (UINT)offsetof(ImDrawVert, uv), D3D12_INPUT_CLASSIFICATION_PER_VERTEX_DATA, 0},
                {"COLOR", 0, DXGI_FORMAT_R8G8B8A8_UNORM, 0, (UINT)offsetof(ImDrawVert, col), D3D12_INPUT_CLASSIFICATION_PER_VERTEX_DATA, 0},
            };
            D3D12_GRAPHICS_PIPELINE_STATE_DESC desc = {};
            desc.NodeMask = 1;
            desc.PrimitiveTopologyType = D3D12_PRIMITIVE_TOPOLOGY_TYPE_TRIANGLE;
            desc.pRootSignature = root;
            desc.SampleMask = UINT_MAX;
            desc.NumRenderTargets = 1;
            desc.RTVFormats[0] = f;
            desc.SampleDesc.Count = 1;
            desc.VS = {vs->GetBufferPointer(), vs->GetBufferSize()};
            desc.PS = {ps->GetBufferPointer(), ps->GetBufferSize()};
            desc.InputLayout = {layout, 3};
            D3D12_RENDER_TARGET_BLEND_DESC& blend = desc.BlendState.RenderTarget[0];
            blend.BlendEnable = true;
            blend.SrcBlend = D3D12_BLEND_SRC_ALPHA;
            blend.DestBlend = D3D12_BLEND_INV_SRC_ALPHA;
            blend.BlendOp = D3D12_BLEND_OP_ADD;
            blend.SrcBlendAlpha = D3D12_BLEND_ONE;
            blend.DestBlendAlpha = D3D12_BLEND_INV_SRC_ALPHA;
            blend.BlendOpAlpha = D3D12_BLEND_OP_ADD;
            blend.RenderTargetWriteMask = D3D12_COLOR_WRITE_ENABLE_ALL;
            desc.RasterizerState.FillMode = D3D12_FILL_MODE_SOLID;
            desc.RasterizerState.CullMode = D3D12_CULL_MODE_NONE;
            desc.RasterizerState.DepthClipEnable = true;
            desc.DepthStencilState.DepthEnable = false;
            desc.DepthStencilState.StencilEnable = false;
            d->CreateGraphicsPipelineState(&desc, IID_PPV_ARGS(&pso));
        }
        if (vs) vs->Release();
        if (ps) ps->Release();
        return pso != nullptr;
    }
};

Dx12 dx12;

// D3D12's: ImGui draws with its own 8-bit pipeline into a texture of ours, then this converts it onto
// the game's buffer, in the buffer's format
struct Dx12Composite {
    ID3D12Device* device = nullptr;
    DXGI_FORMAT format = DXGI_FORMAT_UNKNOWN;
    unsigned made_for = 0;
    ID3D12RootSignature* root = nullptr;
    ID3D12PipelineState* pso = nullptr;

    void release() {
        ::release(pso);
        ::release(root);
        device = nullptr;
    }

    bool make(ID3D12Device* d, DXGI_FORMAT f) {
        if (d == device && f == format && made_for == generation && pso) return true;
        release();
        device = d;
        format = f;
        made_for = generation;

        D3D12_DESCRIPTOR_RANGE range = {};
        range.RangeType = D3D12_DESCRIPTOR_RANGE_TYPE_SRV;
        range.NumDescriptors = 1;
        D3D12_ROOT_PARAMETER param = {};
        param.ParameterType = D3D12_ROOT_PARAMETER_TYPE_DESCRIPTOR_TABLE;
        param.DescriptorTable.NumDescriptorRanges = 1;
        param.DescriptorTable.pDescriptorRanges = &range;
        param.ShaderVisibility = D3D12_SHADER_VISIBILITY_PIXEL;
        D3D12_STATIC_SAMPLER_DESC sampler = {};
        sampler.Filter = D3D12_FILTER_MIN_MAG_MIP_POINT;
        sampler.AddressU = sampler.AddressV = sampler.AddressW = D3D12_TEXTURE_ADDRESS_MODE_CLAMP;
        sampler.ComparisonFunc = D3D12_COMPARISON_FUNC_ALWAYS;
        sampler.MaxLOD = D3D12_FLOAT32_MAX;
        sampler.ShaderVisibility = D3D12_SHADER_VISIBILITY_PIXEL;
        D3D12_ROOT_SIGNATURE_DESC root_desc = {};
        root_desc.NumParameters = 1;
        root_desc.pParameters = &param;
        root_desc.NumStaticSamplers = 1;
        root_desc.pStaticSamplers = &sampler;
        ID3DBlob* blob = nullptr;
        if (FAILED(tuft_lazy_D3D12SerializeRootSignature()(&root_desc, D3D_ROOT_SIGNATURE_VERSION_1, &blob, nullptr))) return false;
        HRESULT hr = d->CreateRootSignature(0, blob->GetBufferPointer(), blob->GetBufferSize(), IID_PPV_ARGS(&root));
        blob->Release();
        if (FAILED(hr)) return false;

        ID3DBlob* vs = compile(vs_composite, "vs_5_0");
        ID3DBlob* ps = compile(ps_composite, "ps_5_0");
        if (vs && ps) {
            D3D12_GRAPHICS_PIPELINE_STATE_DESC desc = {};
            desc.NodeMask = 1;
            desc.PrimitiveTopologyType = D3D12_PRIMITIVE_TOPOLOGY_TYPE_TRIANGLE;
            desc.pRootSignature = root;
            desc.SampleMask = UINT_MAX;
            desc.NumRenderTargets = 1;
            desc.RTVFormats[0] = f;
            desc.SampleDesc.Count = 1;
            desc.VS = {vs->GetBufferPointer(), vs->GetBufferSize()};
            desc.PS = {ps->GetBufferPointer(), ps->GetBufferSize()};
            D3D12_RENDER_TARGET_BLEND_DESC& blend = desc.BlendState.RenderTarget[0];
            blend.BlendEnable = true;
            blend.SrcBlend = D3D12_BLEND_ONE;
            blend.DestBlend = D3D12_BLEND_INV_SRC_ALPHA;
            blend.BlendOp = D3D12_BLEND_OP_ADD;
            blend.SrcBlendAlpha = D3D12_BLEND_ONE;
            blend.DestBlendAlpha = D3D12_BLEND_INV_SRC_ALPHA;
            blend.BlendOpAlpha = D3D12_BLEND_OP_ADD;
            blend.RenderTargetWriteMask = D3D12_COLOR_WRITE_ENABLE_ALL;
            desc.RasterizerState.FillMode = D3D12_FILL_MODE_SOLID;
            desc.RasterizerState.CullMode = D3D12_CULL_MODE_NONE;
            desc.RasterizerState.DepthClipEnable = true;
            desc.DepthStencilState.DepthEnable = false;
            desc.DepthStencilState.StencilEnable = false;
            d->CreateGraphicsPipelineState(&desc, IID_PPV_ARGS(&pso));
        }
        if (vs) vs->Release();
        if (ps) ps->Release();
        return pso != nullptr;
    }
};

Dx12Composite dx12_composite;

} // namespace

extern "C" void tuft_imgui_hdr_set(int m, float white) {
    if (m == mode && white == sdr_white) return;
    mode = m;
    sdr_white = white;
    generation++;
}

extern "C" void tuft_imgui_hdr_release(void) {
    release(dx10.shader);
    dx10.device = nullptr;
    release(dx11.shader);
    dx11.device = nullptr;
    dx11_composite.release();
    dx10_composite.release();
    dx12.release();
    dx12_composite.release();
}

extern "C" ID3D12Resource* tuft_imgui_hdr_dx12_texture(ID3D12Device* device, UINT width, UINT height, D3D12_CPU_DESCRIPTOR_HANDLE rtv, D3D12_CPU_DESCRIPTOR_HANDLE srv) {
    D3D12_HEAP_PROPERTIES heap = {};
    heap.Type = D3D12_HEAP_TYPE_DEFAULT;
    D3D12_RESOURCE_DESC desc = {};
    desc.Dimension = D3D12_RESOURCE_DIMENSION_TEXTURE2D;
    desc.Width = width;
    desc.Height = height;
    desc.DepthOrArraySize = 1;
    desc.MipLevels = 1;
    desc.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
    desc.SampleDesc.Count = 1;
    desc.Layout = D3D12_TEXTURE_LAYOUT_UNKNOWN;
    desc.Flags = D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET;
    D3D12_CLEAR_VALUE clear = {};
    clear.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
    ID3D12Resource* texture = nullptr;
    if (FAILED(device->CreateCommittedResource(&heap, D3D12_HEAP_FLAG_NONE, &desc, D3D12_RESOURCE_STATE_PIXEL_SHADER_RESOURCE, &clear, IID_PPV_ARGS(&texture)))) return nullptr;
    device->CreateRenderTargetView(texture, nullptr, rtv);
    device->CreateShaderResourceView(texture, nullptr, srv);
    return texture;
}

extern "C" void tuft_imgui_hdr_dx12_clear(ID3D12GraphicsCommandList* list, D3D12_CPU_DESCRIPTOR_HANDLE rtv) {
    const float clear[4] = {0, 0, 0, 0};
    list->ClearRenderTargetView(rtv, clear, 0, nullptr);
}

extern "C" bool tuft_imgui_hdr_dx12_composite(ID3D12Device* device, ID3D12GraphicsCommandList* list, DXGI_FORMAT format, D3D12_GPU_DESCRIPTOR_HANDLE srv, UINT width, UINT height) {
    if (mode == 0 || !dx12_composite.make(device, format)) return false;
    list->SetGraphicsRootSignature(dx12_composite.root);
    list->SetPipelineState(dx12_composite.pso);
    list->SetGraphicsRootDescriptorTable(0, srv);
    D3D12_VIEWPORT vp = {0, 0, (float)width, (float)height, 0, 1};
    list->RSSetViewports(1, &vp);
    D3D12_RECT scissor = {0, 0, (LONG)width, (LONG)height};
    list->RSSetScissorRects(1, &scissor);
    list->IASetPrimitiveTopology(D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
    list->DrawInstanced(3, 1, 0, 0);
    return true;
}

extern "C" bool tuft_imgui_hdr_dx10_begin(ID3D10Device* device, ID3D10RenderTargetView* target) {
    if (mode == 0) return false;
    UINT w, h;
    targetSize(target, &w, &h);
    if (w == 0 || h == 0 || !dx10_composite.shaders(device) || !dx10_composite.sized(w, h)) return false;
    const float clear[4] = {0, 0, 0, 0};
    device->ClearRenderTargetView(dx10_composite.rtv, clear);
    device->OMSetRenderTargets(1, &dx10_composite.rtv, nullptr);
    return true;
}

extern "C" void tuft_imgui_hdr_dx10_end(ID3D10Device* device, ID3D10RenderTargetView* target) {
    Dx10Composite& d = dx10_composite;

    ID3D10BlendState* old_blend = nullptr;
    float old_factor[4];
    UINT old_mask = 0;
    device->OMGetBlendState(&old_blend, old_factor, &old_mask);
    ID3D10DepthStencilState* old_depth = nullptr;
    UINT old_ref = 0;
    device->OMGetDepthStencilState(&old_depth, &old_ref);
    ID3D10RasterizerState* old_raster = nullptr;
    device->RSGetState(&old_raster);
    UINT old_viewports = D3D10_VIEWPORT_AND_SCISSORRECT_OBJECT_COUNT_PER_PIPELINE;
    D3D10_VIEWPORT viewports[D3D10_VIEWPORT_AND_SCISSORRECT_OBJECT_COUNT_PER_PIPELINE];
    device->RSGetViewports(&old_viewports, viewports);
    ID3D10VertexShader* old_vs = nullptr;
    device->VSGetShader(&old_vs);
    ID3D10PixelShader* old_ps = nullptr;
    device->PSGetShader(&old_ps);
    ID3D10ShaderResourceView* old_srv = nullptr;
    device->PSGetShaderResources(0, 1, &old_srv);
    ID3D10InputLayout* old_layout = nullptr;
    device->IAGetInputLayout(&old_layout);
    D3D10_PRIMITIVE_TOPOLOGY old_topology;
    device->IAGetPrimitiveTopology(&old_topology);

    device->OMSetRenderTargets(1, &target, nullptr);
    const float factor[4] = {0, 0, 0, 0};
    device->OMSetBlendState(d.blend, factor, 0xffffffff);
    device->OMSetDepthStencilState(d.depth, 0);
    device->RSSetState(d.raster);
    D3D10_VIEWPORT vp = {0, 0, d.width, d.height, 0, 1};
    device->RSSetViewports(1, &vp);
    device->IASetInputLayout(nullptr);
    device->IASetPrimitiveTopology(D3D10_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
    device->VSSetShader(d.vs);
    device->PSSetShader(d.ps);
    device->PSSetShaderResources(0, 1, &d.srv);
    device->Draw(3, 0);

    ID3D10ShaderResourceView* none = nullptr;
    device->PSSetShaderResources(0, 1, old_srv ? &old_srv : &none);
    device->OMSetBlendState(old_blend, old_factor, old_mask);
    device->OMSetDepthStencilState(old_depth, old_ref);
    device->RSSetState(old_raster);
    device->RSSetViewports(old_viewports, viewports);
    device->VSSetShader(old_vs);
    device->PSSetShader(old_ps);
    device->IASetInputLayout(old_layout);
    device->IASetPrimitiveTopology(old_topology);
    if (old_blend) old_blend->Release();
    if (old_depth) old_depth->Release();
    if (old_raster) old_raster->Release();
    if (old_vs) old_vs->Release();
    if (old_ps) old_ps->Release();
    if (old_srv) old_srv->Release();
    if (old_layout) old_layout->Release();
}

extern "C" bool tuft_imgui_hdr_dx11_begin(ID3D11Device* device, ID3D11DeviceContext* context, ID3D11RenderTargetView* target) {
    if (mode == 0) return false;
    UINT w, h;
    targetSize(target, &w, &h);
    if (w == 0 || h == 0 || !dx11_composite.shaders(device) || !dx11_composite.sized(w, h)) return false;
    const float clear[4] = {0, 0, 0, 0};
    context->ClearRenderTargetView(dx11_composite.rtv, clear);
    context->OMSetRenderTargets(1, &dx11_composite.rtv, nullptr);
    return true;
}

extern "C" void tuft_imgui_hdr_dx11_end(ID3D11DeviceContext* context, ID3D11RenderTargetView* target) {
    Dx11Composite& d = dx11_composite;

    // Ours only for the one draw, then the game's back as they were
    ID3D11BlendState* old_blend = nullptr;
    float old_factor[4];
    UINT old_mask = 0;
    context->OMGetBlendState(&old_blend, old_factor, &old_mask);
    ID3D11DepthStencilState* old_depth = nullptr;
    UINT old_ref = 0;
    context->OMGetDepthStencilState(&old_depth, &old_ref);
    ID3D11RasterizerState* old_raster = nullptr;
    context->RSGetState(&old_raster);
    UINT old_viewports = D3D11_VIEWPORT_AND_SCISSORRECT_OBJECT_COUNT_PER_PIPELINE;
    D3D11_VIEWPORT viewports[D3D11_VIEWPORT_AND_SCISSORRECT_OBJECT_COUNT_PER_PIPELINE];
    context->RSGetViewports(&old_viewports, viewports);
    ID3D11VertexShader* old_vs = nullptr;
    context->VSGetShader(&old_vs, nullptr, nullptr);
    ID3D11PixelShader* old_ps = nullptr;
    context->PSGetShader(&old_ps, nullptr, nullptr);
    ID3D11ShaderResourceView* old_srv = nullptr;
    context->PSGetShaderResources(0, 1, &old_srv);
    ID3D11InputLayout* old_layout = nullptr;
    context->IAGetInputLayout(&old_layout);
    D3D11_PRIMITIVE_TOPOLOGY old_topology;
    context->IAGetPrimitiveTopology(&old_topology);

    context->OMSetRenderTargets(1, &target, nullptr);
    const float factor[4] = {0, 0, 0, 0};
    context->OMSetBlendState(d.blend, factor, 0xffffffff);
    context->OMSetDepthStencilState(d.depth, 0);
    context->RSSetState(d.raster);
    D3D11_VIEWPORT vp = {0, 0, (float)d.width, (float)d.height, 0, 1};
    context->RSSetViewports(1, &vp);
    context->IASetInputLayout(nullptr);
    context->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
    context->VSSetShader(d.vs, nullptr, 0);
    context->PSSetShader(d.ps, nullptr, 0);
    context->PSSetShaderResources(0, 1, &d.srv);
    context->Draw(3, 0);

    // Unbound, so it can be drawn into again next frame
    ID3D11ShaderResourceView* none = nullptr;
    context->PSSetShaderResources(0, 1, old_srv ? &old_srv : &none);
    context->OMSetBlendState(old_blend, old_factor, old_mask);
    context->OMSetDepthStencilState(old_depth, old_ref);
    context->RSSetState(old_raster);
    context->RSSetViewports(old_viewports, viewports);
    context->VSSetShader(old_vs, nullptr, 0);
    context->PSSetShader(old_ps, nullptr, 0);
    context->IASetInputLayout(old_layout);
    context->IASetPrimitiveTopology(old_topology);
    if (old_blend) old_blend->Release();
    if (old_depth) old_depth->Release();
    if (old_raster) old_raster->Release();
    if (old_vs) old_vs->Release();
    if (old_ps) old_ps->Release();
    if (old_srv) old_srv->Release();
    if (old_layout) old_layout->Release();
}

extern "C" void tuft_imgui_hdr_dx10_callback(const ImDrawList*, const ImDrawCmd*) {
    auto* rs = (ImGui_ImplDX10_RenderState*)ImGui::GetPlatformIO().Renderer_RenderState;
    if (!rs || mode == 0) return;
    ID3D10PixelShader* ps = dx10.get(rs->Device, [](ID3D10Device* d, ID3DBlob* blob, ID3D10PixelShader** out) {
        d->CreatePixelShader(blob->GetBufferPointer(), blob->GetBufferSize(), out);
    });
    if (ps) rs->Device->PSSetShader(ps);
}

extern "C" void tuft_imgui_hdr_dx11_callback(const ImDrawList*, const ImDrawCmd*) {
    auto* rs = (ImGui_ImplDX11_RenderState*)ImGui::GetPlatformIO().Renderer_RenderState;
    if (!rs || mode == 0) return;
    ID3D11PixelShader* ps = dx11.get(rs->Device, [](ID3D11Device* d, ID3DBlob* blob, ID3D11PixelShader** out) {
        d->CreatePixelShader(blob->GetBufferPointer(), blob->GetBufferSize(), nullptr, out);
    });
    if (ps) rs->DeviceContext->PSSetShader(ps, nullptr, 0);
}

extern "C" void tuft_imgui_hdr_dx12_callback(const ImDrawList*, const ImDrawCmd* cmd) {
    auto* rs = (ImGui_ImplDX12_RenderState*)ImGui::GetPlatformIO().Renderer_RenderState;
    if (!rs) return;
    const DXGI_FORMAT format = (DXGI_FORMAT)(uintptr_t)cmd->UserCallbackData;
    if (rs->Device != dx12.device || format != dx12.format || dx12.made_for != generation) dx12.make(rs->Device, format);
    if (!dx12.pso) return;

    // Switching root signature drops its arguments, so set the projection again
    const ImDrawData* dd = ImGui::GetMainViewport()->DrawData;
    const float L = dd->DisplayPos.x, R = dd->DisplayPos.x + dd->DisplaySize.x;
    const float T = dd->DisplayPos.y, B = dd->DisplayPos.y + dd->DisplaySize.y;
    const float mvp[4][4] = {
        {2.0f / (R - L), 0.0f, 0.0f, 0.0f},
        {0.0f, 2.0f / (T - B), 0.0f, 0.0f},
        {0.0f, 0.0f, 0.5f, 0.0f},
        {(R + L) / (L - R), (T + B) / (B - T), 0.5f, 1.0f},
    };
    rs->CommandList->SetGraphicsRootSignature(dx12.root);
    rs->CommandList->SetPipelineState(dx12.pso);
    rs->CommandList->SetGraphicsRoot32BitConstants(0, 16, mvp, 0);
}