#include "NVMeSMARTBridge.h"

IOReturn MacTernReadNVMeSMART(io_service_t service, NVMeSMARTData *data)
{
    IOCFPlugInInterface **plugin = NULL;
    SInt32 score = 0;
    IOReturn status = IOCreatePlugInInterfaceForService(
        service, kIONVMeSMARTUserClientTypeID, kIOCFPlugInInterfaceID, &plugin, &score
    );
    if (status != kIOReturnSuccess) {
        return status;
    }
    if (plugin == NULL) {
        return kIOReturnUnsupported;
    }

    IONVMeSMARTInterface **smart = NULL;
    HRESULT result = (*plugin)->QueryInterface(
        plugin, CFUUIDGetUUIDBytes(kIONVMeSMARTInterfaceID), (LPVOID *)&smart
    );
    if (result == 0 && smart != NULL) {
        status = (*smart)->SMARTReadData(smart, data);
        (*smart)->Release(smart);
    } else {
        status = kIOReturnUnsupported;
    }

    IODestroyPlugInInterface(plugin);
    return status;
}

IOReturn MacTernReadATASMART(io_service_t service, ATASMARTData *data, int *thresholdExceeded)
{
    *thresholdExceeded = -1;
    IOCFPlugInInterface **plugin = NULL;
    SInt32 score = 0;
    IOReturn status = IOCreatePlugInInterfaceForService(
        service, kIOATASMARTUserClientTypeID, kIOCFPlugInInterfaceID, &plugin, &score
    );
    if (status != kIOReturnSuccess) {
        return status;
    }
    if (plugin == NULL) {
        return kIOReturnUnsupported;
    }

    IOATASMARTInterface **smart = NULL;
    HRESULT result = (*plugin)->QueryInterface(
        plugin, CFUUIDGetUUIDBytes(kIOATASMARTInterfaceID), (LPVOID *)&smart
    );
    if (result == 0 && smart != NULL) {
        Boolean exceeded = false;
        if ((*smart)->SMARTReturnStatus != NULL
            && (*smart)->SMARTReturnStatus(smart, &exceeded) == kIOReturnSuccess) {
            *thresholdExceeded = exceeded ? 1 : 0;
        }
        status = (*smart)->SMARTReadData != NULL ? (*smart)->SMARTReadData(smart, data) : kIOReturnUnsupported;
        if (status == kIOReturnSuccess && (*smart)->SMARTValidateReadData != NULL) {
            status = (*smart)->SMARTValidateReadData(smart, data);
        }
        (*smart)->Release(smart);
    } else {
        status = kIOReturnUnsupported;
    }

    IODestroyPlugInInterface(plugin);
    return status;
}
