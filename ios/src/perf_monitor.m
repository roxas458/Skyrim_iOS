#import "perf_monitor.h"
#import <UIKit/UIKit.h>
#import <mach/mach.h>
#include "ios_perf.h"
#include <stdio.h>
static void snapshot(NSString *reason) {
    task_vm_info_data_t vm={0};mach_msg_type_number_t count=TASK_VM_INFO_COUNT;
    kern_return_t rc=task_info(mach_task_self(),TASK_VM_INFO,(task_info_t)&vm,&count);
    NSProcessInfo *p=NSProcessInfo.processInfo;
    fprintf(stderr,"perf: %s thermal=%ld low_power=%d physical_ram_mib=%llu",
       reason.UTF8String,(long)p.thermalState,p.lowPowerModeEnabled,(unsigned long long)(p.physicalMemory/1048576));
    if(rc==KERN_SUCCESS)fprintf(stderr," footprint_mib=%.1f",(double)vm.phys_footprint/1048576);
    fputc('\n',stderr);
}
void ios_perf_monitor_start(void) {
    static dispatch_once_t once;
    dispatch_once(&once,^{
        snapshot(@"startup");
        NSNotificationCenter *n=NSNotificationCenter.defaultCenter;
        for(NSString *name in @[NSProcessInfoThermalStateDidChangeNotification,NSProcessInfoPowerStateDidChangeNotification,UIApplicationDidReceiveMemoryWarningNotification]){
            [n addObserverForName:name object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note){snapshot(note.name);}];
        }
    });
}
