#ifndef MacTern_NVMeSMARTBridge_h
#define MacTern_NVMeSMARTBridge_h

#include <IOKit/storage/nvme/NVMeSMARTLibExternal.h>
#include <IOKit/storage/ata/ATASMARTLib.h>

IOReturn MacTernReadNVMeSMART(io_service_t service, NVMeSMARTData *data);
// thresholdExceeded is -1 when the drive does not report threshold status.
IOReturn MacTernReadATASMART(io_service_t service, ATASMARTData *data, int *thresholdExceeded);

#endif
