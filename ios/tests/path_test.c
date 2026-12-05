#include "ios_paths.h"
#include <assert.h>
#include <string.h>
#include <stdio.h>
int main(void) {
    char out[1024];
    const char *g="/app/Game", *s="/app/Save";
    assert(ios_map_guest_path("C:\\Skyrim\\Data\\Skyrim.esm",g,s,out,sizeof out));
    assert(!strcmp(out,"/app/Game/Data/Skyrim.esm"));
    assert(ios_map_guest_path("C:\\Users\\Player\\Documents\\My Games\\Skyrim\\Saves",g,s,out,sizeof out));
    assert(!strcmp(out,"/app/Save/Documents/My Games/Skyrim/Saves"));
    assert(ios_map_guest_path(".\\Data\\*.bsa",g,s,out,sizeof out));
    assert(!strcmp(out,"/app/Game/Data/*.bsa"));
    assert(!ios_map_guest_path("Data/../outside",g,s,out,sizeof out) && !out[0]);
    assert(!ios_map_guest_path("\\\\server\\share",g,s,out,sizeof out));
    assert(!ios_map_guest_path("C:relative",g,s,out,sizeof out));
    assert(!ios_map_guest_path("Data/Skyrim.esm",g,s,out,8));
    assert(ios_match_guest_name("*.BSA","Skyrim - Misc.bsa"));
    assert(!ios_match_guest_name("*.esm","test.esp"));
    puts("guest path tests passed");
}
