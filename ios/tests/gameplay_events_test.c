#include "ios_gameplay.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>
int main(int argc,char **argv) {
    assert(argc==2);
    ios_gameplay_present(0); /* inactive fixture must be harmless */
    assert(ios_gameplay_begin(argv[1]));
    ios_gameplay_event("guest_entry",1,0);
    for(int i=0;i<120;i++)ios_gameplay_present(0);
    ios_gameplay_present(1);
    ios_gameplay_end(0);
    char path[1200],line[256];snprintf(path,sizeof path,"%s/gameplay-events.tsv",argv[1]);
    FILE *f=fopen(path,"r");assert(f);
    int first=0,totals=0,returned=0;
    assert(fgets(line,sizeof line,f)&&!strcmp(line,"skyrim-ios-gameplay-v1\n"));
    while(fgets(line,sizeof line,f)) {
        if(strstr(line,"\tfirst_present\t1\t0"))++first;
        if(strstr(line,"\tpresent_totals\t120\t1"))++totals;
        if(strstr(line,"\truntime_return\t0\t0"))++returned;
    }
    fclose(f);assert(first==1&&totals>=1&&returned==1);
    puts("PASS: real C telemetry writer (synthetic events)");
    return 0;
}
