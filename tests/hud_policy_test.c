#include "FNVHUDPolicy.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>
int main(void){
    assert(FNVHUDResetForMode(0,FNVModeMenu));
    assert(FNVHUDResetForMode(FNVModeDialogue,0));
    assert(FNVHUDResetForMode(FNVModeFrontend,FNVModeMenu));
    assert(!FNVHUDResetForMode(FNVModeMenu,FNVModeMenu|FNVModeJournal));
    unsigned primary=0,interact=0,sprint=0;
    for(unsigned i=0;i<kFNVControlCount;i++){
        const FNVControl *c=&kFNVControls[i];
        if(!strcmp(c->id,"primary")){assert(FNVHUDReleaseForWeapon(c,0)&&FNVHUDReleaseForWeapon(c,1));primary++;}
        if(!strcmp(c->id,"interact")){assert(FNVHUDReleaseForWeapon(c,0)&&!FNVHUDReleaseForWeapon(c,1));interact++;}
        if(!strcmp(c->id,"sprint")){assert(!FNVHUDReleaseForWeapon(c,0)&&!FNVHUDReleaseForWeapon(c,1));sprint++;}
    }
    assert(primary==1&&interact==1&&sprint==1);
    assert(FNVHUDMenuShortcut(0x0001)&&FNVHUDMenuShortcut(0x0010)&&!FNVHUDMenuShortcut(0x1000));
    double last=-1;
    assert(!FNVHUDHapticPulse(&last,0,1,1.0)&&last==-1);
    assert(!FNVHUDHapticPulse(&last,1,0,1.0)&&last==-1);
    assert(FNVHUDHapticPulse(&last,1,1,1.0));
    assert(!FNVHUDHapticPulse(&last,3,1,1.02));
    assert(FNVHUDHapticPulse(&last,2,1,1.05));
    assert(FNVHUDHapticPulse(&last,1,1,.5));
    assert(FNVHUDHapticLevel(-4)==0&&FNVHUDHapticLevel(99)==3);
    puts("PASS: contextual input release, favorites menu shortcut and haptic cooldown");
    return 0;
}
