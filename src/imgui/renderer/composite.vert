#version 450 core
// A triangle over the whole screen, for drawing our SDR texture onto the game's HDR image.
// Build with glslangValidator -V -o composite.vert.spv composite.vert

out gl_PerVertex { vec4 gl_Position; };

void main()
{
    vec2 uv = vec2((gl_VertexIndex << 1) & 2, gl_VertexIndex & 2);
    gl_Position = vec4(uv * 2.0 - 1.0, 0, 1);
}
