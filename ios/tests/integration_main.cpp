// Synthetic fixture only; does not load or execute original game files.
#include <SDL.h>
#include <d3d9.h>
#include <cstdio>
#include <cstdlib>
#include <cstring>
extern "C" {
#include "rt.h"
int ios_fixture_init(void);
void platform_init(void);
void *platform_window(void);
}
static int report(int ok,const char *message) {
    fprintf(stderr,"integration: %s: %s\n",ok?"PASS":"FAIL",message);
    SDL_ShowSimpleMessageBox(ok?SDL_MESSAGEBOX_INFORMATION:SDL_MESSAGEBOX_ERROR,"iOS integration fixture (not the game)",message,nullptr);
    return ok?0:1;
}
int SDL_main(int argc,char **argv) {
    (void)argc;(void)argv; SDL_SetMainReady();
    char *pref=SDL_GetPrefPath("SkyrimIOS","Integration");
    if(!pref)return report(0,"No writable fixture directory");
    if(std::strlen(pref)>=sizeof g_save_dir){SDL_free(pref);return report(0,"Fixture path too long");}
    std::snprintf(g_save_dir,sizeof g_save_dir,"%s",pref);
    setenv("DXVK_LOG_PATH",pref,1);setenv("DXVK_STATE_CACHE_PATH",pref,1);SDL_free(pref);
    if(!ios_fixture_init())return report(0,"Synthetic guest dispatch or allocation failed");
    fprintf(stderr,"integration: PASS synthetic guest dispatch\n");
    platform_init();
    IDirect3D9 *d3d=nullptr;IDirect3DDevice9 *device=nullptr;
    HRESULT hr=E_FAIL;unsigned presented=0;
    try {
        d3d=Direct3DCreate9(D3D_SDK_VERSION);
        if(d3d) {
            D3DPRESENT_PARAMETERS pp={};
            pp.BackBufferWidth=640;pp.BackBufferHeight=360;pp.BackBufferFormat=D3DFMT_X8R8G8B8;
            pp.BackBufferCount=1;pp.SwapEffect=D3DSWAPEFFECT_DISCARD;pp.hDeviceWindow=(HWND)platform_window();
            pp.Windowed=TRUE;pp.PresentationInterval=D3DPRESENT_INTERVAL_ONE;
            hr=d3d->CreateDevice(0,D3DDEVTYPE_HAL,pp.hDeviceWindow,D3DCREATE_HARDWARE_VERTEXPROCESSING|D3DCREATE_MULTITHREADED,&pp,&device);
            fprintf(stderr,"integration: CreateDevice hr=%08x\n",(unsigned)hr);
            if(SUCCEEDED(hr)&&device) for(unsigned i=0;i<120;++i) {
                SDL_Event e;while(SDL_PollEvent(&e)) if(e.type==SDL_QUIT||e.type==SDL_APP_WILLENTERBACKGROUND)goto done;
                hr=device->Clear(0,nullptr,D3DCLEAR_TARGET,D3DCOLOR_XRGB(24,80,(i*2)%255),1.0f,0);if(FAILED(hr))break;
                hr=device->Present(nullptr,nullptr,nullptr,nullptr);if(FAILED(hr))break;++presented;
            }
        }
    } catch(...) {fprintf(stderr,"integration: DXVK exception\n");hr=E_FAIL;}
done:
    if(device)device->Release();if(d3d)d3d->Release();
    fprintf(stderr,"integration: presented=%u hr=%08x\n",presented,(unsigned)hr);
    int rc=report(presented==120&&SUCCEEDED(hr),presented==120&&SUCCEEDED(hr)?"Synthetic dispatch and 120 Present calls completed. Confirm visible frames.":"Graphics test incomplete; inspect logs.");
    SDL_Quit();return rc;
}
