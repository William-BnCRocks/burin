// The same strip in every instance, expanded in pixel coordinates.
static const char *vs =
    "#version 330 core\n"
    "layout(location=0) in vec4 bounds;layout(location=1) in float radius;"
    "layout(location=2) in vec4 ink;layout(location=3) in float weight;"
    "layout(location=4) in uint kind;uniform vec2 size;"
    "out vec2 p;flat out vec4 r;flat out float k;flat out vec4 color;flat out uint shape;"
    "void main(){vec2 u=vec2(gl_VertexID&1, gl_VertexID>>1);"
    "r=bounds;shape=kind;color=ink;k=kind==0u?radius:weight*0.5;"
    "vec2 a=bounds.xy,b=bounds.zw;"
    "p=kind==0u?a+u*b+(u*2.-1.):mix(min(a,b),max(a,b),u)+(u*2.-1.)*(k+1.);"
    "gl_Position=vec4(p/size*vec2(2.,-2.)+vec2(-1.,1.),0.,1.);}";
static const char *fs =
    "#version 330 core\n"
    "in vec2 p;flat in vec4 r;flat in float k;flat in vec4 color;flat in uint shape;"
    "out vec4 outColor;"
    "void main(){float d;if(shape==0u){vec2 halfsize=r.zw*0.5;"
    "float radius=min(k,min(halfsize.x,halfsize.y));vec2 q=abs(p-r.xy-halfsize)-halfsize+radius;"
    "d=length(max(q,0.))+min(max(q.x,q.y),0.)-radius;}"
    "else {vec2 v=r.zw-r.xy,delta=p-r.xy;float t=clamp(dot(delta,v)/max(dot(v,v),1e-8),0.,1.);"
    "d=length(delta-v*t)-k;}"
    "outColor=vec4(color.rgb,color.a*clamp(0.5-d,0.,1.));}";
static const char *text_vs =
    "#version 330 core\n"
    "uniform vec2 size;out vec2 uv;"
    "void main(){uv=vec2(gl_VertexID&1,gl_VertexID>>1);"
    "gl_Position=vec4(uv*vec2(768.,56.)/size*vec2(2.,-2.)+vec2(-1.,1.),0.,1.);}";
static const char *text_fs = "#version 330 core\n"
                             "in vec2 uv;uniform sampler2D atlas;out vec4 outColor;"
                             "void main(){outColor=vec4(1.,1.,1.,texture(atlas,uv).a);}";
static GLuint shader(GLenum type, const char *source) {
    GLuint handle = glCreateShader(type);
    glShaderSource(handle, 1, &source, NULL);
    glCompileShader(handle);
    GLint ok;
    glGetShaderiv(handle, GL_COMPILE_STATUS, &ok);
    if (!ok) {
        char error[2048];
        glGetShaderInfoLog(handle, sizeof error, NULL, error);
        g_error("%s", error);
    }
    return handle;
}
static GLuint program(const char *source1, const char *source2) {
    GLuint p = glCreateProgram();
    GLuint v = shader(GL_VERTEX_SHADER, source1), f = shader(GL_FRAGMENT_SHADER, source2);
    glAttachShader(p, v);
    glAttachShader(p, f);
    glLinkProgram(p);
    GLint ok;
    glGetProgramiv(p, GL_LINK_STATUS, &ok);
    if (!ok)
        g_error("Link");
    glDeleteShader(v);
    glDeleteShader(f);
    glUseProgram(p);
    glUniform2f(glGetUniformLocation(p, "size"), width, height);
    return p;
}
static GLuint vao, buffer, shapes, words, texture;
static cairo_surface_t *title_surface;
static cairo_t *title_context;
static void init_gl(void) {
    glGenVertexArrays(1, &vao);
    glBindVertexArray(vao);
    glGenBuffers(1, &buffer);
    glBindBuffer(GL_ARRAY_BUFFER, buffer);
    const int fields[] = {4, 1, 4, 1};
    const uintptr_t offsets[] = {0, 16, 32, 96};
    for (int i = 0; i < 4; i++)
        glVertexAttribPointer(i, fields[i], GL_FLOAT, GL_FALSE, 128, (void *)offsets[i]);
    glVertexAttribIPointer(4, 1, GL_UNSIGNED_INT, 128, (void *)112);
    for (int i = 0; i < 5; i++) {
        glEnableVertexAttribArray(i);
        glVertexAttribDivisor(i, 1);
    }
    shapes = program(vs, fs);
    if (mode == 2) {
        words = program(text_vs, text_fs);
        glGenTextures(1, &texture);
        glBindTexture(GL_TEXTURE_2D, texture);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
        glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, 768, 56, 0, GL_BGRA, GL_UNSIGNED_BYTE, NULL);
        title_surface = cairo_image_surface_create(CAIRO_FORMAT_ARGB32, 768, 56);
        title_context = cairo_create(title_surface);
        cairo_set_font_size(title_context, 30);
    }
}
static void draw_gl(unsigned n) {
    if (!vao)
        init_gl();
    glViewport(0, 0, width, height);
    glDisable(GL_DEPTH_TEST);
    glDisable(GL_SCISSOR_TEST);
    glEnable(GL_BLEND);
    glBlendFuncSeparate(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA, GL_ONE, GL_ONE_MINUS_SRC_ALPHA);
    glClearColor(0, 0, 0, 1);
    glClear(GL_COLOR_BUFFER_BIT);
    glUseProgram(shapes);
    glBindVertexArray(vao);
    glBindBuffer(GL_ARRAY_BUFFER, buffer);
    glBufferData(GL_ARRAY_BUFFER, n * 128, live_records(), GL_STREAM_DRAW);
    glDrawArraysInstanced(GL_TRIANGLE_STRIP, 0, 4, n);
    if (mode == 2) {
        cairo_set_operator(title_context, CAIRO_OPERATOR_CLEAR);
        cairo_paint(title_context);
        cairo_set_operator(title_context, CAIRO_OPERATOR_OVER);
        cairo_set_source_rgb(title_context, 1, 1, 1);
        cairo_move_to(title_context, 12, 40);
        cairo_show_text(title_context, text);
        cairo_surface_flush(title_surface);
        glUseProgram(words);
        glActiveTexture(GL_TEXTURE0);
        glBindTexture(GL_TEXTURE_2D, texture);
        glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, 768, 56, GL_BGRA, GL_UNSIGNED_BYTE,
                        cairo_image_surface_get_data(title_surface));
        glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
    }
    glFinish();
    if (glGetError() != GL_NO_ERROR)
        g_error("GL draw");
}
