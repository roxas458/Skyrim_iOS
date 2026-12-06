// Independently authored graphics smoke test. Never loads original game files.
#include <SDL.h>
#include <d3d9.h>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <cstdint>
#include <TargetConditionals.h>
extern "C" {
#include "rt.h"
int ios_fixture_init(void);
#ifdef IOS_REGISTRY_FIXTURE
int ios_registry_fixture(const char *directory);
#endif
int ios_graphics_documents(char *out, size_t capacity);
void platform_init(void);
void *platform_window(void);
}
static unsigned presented=0;
static bool dispatch_ok=false,device_ok=false,pixel_ok=false;
static bool write_status(const char *state,const char *phase,HRESULT hr) {
    char path[1200],tmp[1200];
    int n=std::snprintf(path,sizeof path,"%s/graphics-result.json",g_save_dir);
    int m=std::snprintf(tmp,sizeof tmp,"%s/graphics-result.tmp",g_save_dir);
    if(n<0||m<0||size_t(n)>=sizeof path||size_t(m)>=sizeof tmp)return false;
    FILE *f=std::fopen(tmp,"w");
    if(!f)return false;
    int written=std::fprintf(f,"{\"state\":\"%s\",\"phase\":\"%s\",\"dispatch\":%s,\"device\":%s,\"readback\":%s,\"presented\":%u,\"hresult\":\"%08x\"}\n",
       state,phase,dispatch_ok?"true":"false",device_ok?"true":"false",pixel_ok?"true":"false",presented,(unsigned)hr);
    int close_result=std::fclose(f);
    if(written<0||close_result!=0)return false;
    return std::rename(tmp,path)==0;
}
static bool read_color(IDirect3DDevice9 *device,HRESULT &hr) {
    IDirect3DSurface9 *target=nullptr,*copy=nullptr;
    D3DSURFACE_DESC desc={};
    D3DLOCKED_RECT rect={};
    bool ok=false;
    hr=device->GetRenderTarget(0,&target);
    if(SUCCEEDED(hr)&&target)hr=target->GetDesc(&desc);
    if(SUCCEEDED(hr)&&target&&(desc.Format==D3DFMT_X8R8G8B8||desc.Format==D3DFMT_A8R8G8B8)) {
        hr=device->CreateOffscreenPlainSurface(desc.Width,desc.Height,desc.Format,D3DPOOL_SYSTEMMEM,&copy,nullptr);
        if(SUCCEEDED(hr)&&copy)hr=device->GetRenderTargetData(target,copy);
        if(SUCCEEDED(hr)&&copy) {
            hr=copy->LockRect(&rect,nullptr,D3DLOCK_READONLY);
            if(SUCCEEDED(hr)) {
                if(rect.pBits&&rect.Pitch>0&&desc.Width>0&&desc.Height>0) {
                    uint32_t pixel=0;
                    const unsigned char *p=static_cast<const unsigned char *>(rect.pBits)+(desc.Height/2)*size_t(rect.Pitch)+(desc.Width/2)*4;
                    std::memcpy(&pixel,p,sizeof pixel);
                    std::fprintf(stderr,"integration: readback RGB=%06x expected=1850a0\n",pixel&0xffffffu);
                    ok=(pixel&0xffffffu)==0x1850a0u;
                }
                HRESULT unlock=copy->UnlockRect();
                if(FAILED(unlock)){hr=unlock;ok=false;}
            }
        }
    } else if(SUCCEEDED(hr)) hr=E_FAIL;
    if(copy)copy->Release();
    if(target)target->Release();
    if(!ok&&SUCCEEDED(hr))hr=E_FAIL;
    return ok;
}
int SDL_main(int argc,char **argv) {
    (void)argc;(void)argv;SDL_SetMainReady();
#if TARGET_OS_SIMULATOR
    char *pref=SDL_GetPrefPath("SkyrimIOS","Integration");
    if(!pref)return 1;
    if(std::strlen(pref)>=sizeof g_save_dir){SDL_free(pref);return 1;}
    std::snprintf(g_save_dir,sizeof g_save_dir,"%s",pref);
    setenv("DXVK_LOG_PATH",pref,1);setenv("DXVK_STATE_CACHE_PATH",pref,1);SDL_free(pref);
#else
    if(!ios_graphics_documents(g_save_dir,sizeof g_save_dir))return 1;
    setenv("DXVK_LOG_PATH",g_save_dir,1);
    setenv("DXVK_STATE_CACHE_PATH",g_save_dir,1);
#endif
    char log[1200];
    int n=std::snprintf(log,sizeof log,"%s/graphics-runtime.log",g_save_dir);
    if(n<0||size_t(n)>=sizeof log||!std::freopen(log,"w",stderr))return 1;
    setvbuf(stderr,nullptr,_IOLBF,0);
#ifdef IOS_REGISTRY_FIXTURE
    // Dedicated simulator-only mode, no original code and no graphics draw.
    int registry_ok=ios_registry_fixture(g_save_dir);
    SDL_Quit();
    return registry_ok?0:1;
#endif
    const char *phase="dispatch";
    HRESULT hr=E_FAIL;
    IDirect3D9 *d3d=nullptr;IDirect3DDevice9 *device=nullptr;
    if(!write_status("running",phase,hr))return 1;
    dispatch_ok=ios_fixture_init()!=0;
    if(dispatch_ok) {
        phase="platform";
        write_status("running",phase,hr);
        platform_init();
        try {
            phase="direct3d";
            write_status("running",phase,hr);
            d3d=Direct3DCreate9(D3D_SDK_VERSION);
            if(d3d) {
                phase="create_device";
                write_status("running",phase,hr);
                D3DPRESENT_PARAMETERS pp={};
                pp.BackBufferWidth=640;pp.BackBufferHeight=360;
                pp.BackBufferFormat=D3DFMT_X8R8G8B8;
                pp.BackBufferCount=1;pp.SwapEffect=D3DSWAPEFFECT_DISCARD;pp.hDeviceWindow=(HWND)platform_window();
                pp.Windowed=TRUE;pp.PresentationInterval=D3DPRESENT_INTERVAL_ONE;
                hr=d3d->CreateDevice(0,D3DDEVTYPE_HAL,pp.hDeviceWindow,D3DCREATE_HARDWARE_VERTEXPROCESSING|D3DCREATE_MULTITHREADED,&pp,&device);
                device_ok=SUCCEEDED(hr)&&device!=nullptr;
                if(device_ok) {
                    phase="readback";
                    write_status("running",phase,hr);
                    hr=device->Clear(0,nullptr,D3DCLEAR_TARGET,D3DCOLOR_XRGB(24,80,160),1.0f,0);
                    if(SUCCEEDED(hr))pixel_ok=read_color(device,hr);
                    if(pixel_ok) {
                        phase="present";
                        write_status("running",phase,hr);
                        for(unsigned i=0;i<120;++i) {
                            SDL_Event e;
                            bool stop=false;
                            while(SDL_PollEvent(&e))if(e.type==SDL_QUIT||e.type==SDL_APP_WILLENTERBACKGROUND)stop=true;
                            if(stop){hr=E_FAIL;break;}
                            phase="clear";
                            if(i<5||i%15==0)write_status("running",phase,hr);
                            hr=device->Clear(0,nullptr,D3DCLEAR_TARGET,D3DCOLOR_XRGB(24,80,(i==119)?160:(i*2)%255),1.0f,0);
                            if(FAILED(hr))break;
                            phase="present";
                            if(i<5||i%15==0)write_status("running",phase,hr);
                            hr=device->Present(nullptr,nullptr,nullptr,nullptr);
                            if(FAILED(hr))break;
                            ++presented;
                            if(i<5||i%15==0)write_status("running","present_returned",hr);
                        }
                    }
                }
            }
        } catch(...) {std::fprintf(stderr,"integration: exception at %s\n",phase);hr=E_FAIL;}
    }
    const bool ok=dispatch_ok&&device_ok&&pixel_ok&&presented==120&&SUCCEEDED(hr);
    const bool saved=write_status(ok?"passed":"failed",ok?"complete":phase,hr);
    std::fprintf(stderr,"integration: %s phase=%s presented=%u hr=%08x\n",ok?"PASS":"FAIL",phase,presented,(unsigned)hr);
    std::fflush(stderr);
    // Simulator automation captures the original final frame and exits.
#if TARGET_OS_SIMULATOR
    if(ok&&saved) {
        Uint32 end=SDL_GetTicks()+12000;
        while(SDL_TICKS_PASSED(end,SDL_GetTicks())) {
            SDL_Event e;while(SDL_PollEvent(&e)){}
            SDL_Delay(20);
        }
    }
#else
    // Keep the device result visible; the JSON is authoritative even if the
    // display changes during backgrounding. No further GPU work in this loop.
    if(device) {
        bool quit=false;
        while(!quit) {
            SDL_Event e;
            while(SDL_PollEvent(&e))if(e.type==SDL_QUIT)quit=true;
            SDL_Delay(50);
        }
    }
#endif
    if(device)device->Release();
    if(d3d)d3d->Release();
    SDL_Quit();
    return ok&&saved?0:1;
}
