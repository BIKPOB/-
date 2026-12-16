#define WIN32_LEAN_AND_MEAN
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <fwpmu.h>
#include <iphlpapi.h>
#include <netioapi.h>
#include <rpcdce.h>
#include <iostream>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

#pragma comment(lib, "Fwpuclnt.lib")
#pragma comment(lib, "Iphlpapi.lib")
#pragma comment(lib, "Ws2_32.lib")

static const GUID kGateProvider =
{ 0x79d2a9c0, 0x6c13, 0x4d90, {0x9c,0x1b,0x45,0x8a,0x11,0x27,0x51,0x00} };
static const GUID kGateSublayer =
{ 0x79d2a9c1, 0x6c13, 0x4d90, {0x9c,0x1b,0x45,0x8a,0x11,0x27,0x51,0x01} };
static const GUID kGateV4 =
{ 0x79d2a9c2, 0x6c13, 0x4d90, {0x9c,0x1b,0x45,0x8a,0x11,0x27,0x51,0x02} };
static const GUID kGateV6 =
{ 0x79d2a9c3, 0x6c13, 0x4d90, {0x9c,0x1b,0x45,0x8a,0x11,0x27,0x51,0x03} };

static int Fail(const wchar_t* operation, DWORD code) {
    std::wcerr << L"ERROR " << operation << L" (" << code << L")" << std::endl;
    return static_cast<int>(code ? code : 1);
}

static DWORD AddBlockFilter(HANDLE engine, const GUID& layer, const GUID& key,
                            const NET_LUID& interfaceLuid,
                            const std::vector<FWP_BYTE_BLOB*>& allowedApps) {
    std::vector<FWPM_FILTER_CONDITION0> conditions;
    FWPM_FILTER_CONDITION0 local{};
    local.fieldKey = FWPM_CONDITION_IP_LOCAL_INTERFACE;
    local.matchType = FWP_MATCH_EQUAL;
    local.conditionValue.type = FWP_UINT64;
    local.conditionValue.uint64 = const_cast<UINT64*>(&interfaceLuid.Value);
    conditions.push_back(local);

    for (auto* app : allowedApps) {
        FWPM_FILTER_CONDITION0 condition{};
        condition.fieldKey = FWPM_CONDITION_ALE_APP_ID;
        condition.matchType = FWP_MATCH_NOT_EQUAL;
        condition.conditionValue.type = FWP_BYTE_BLOB_TYPE;
        condition.conditionValue.byteBlob = app;
        conditions.push_back(condition);
    }

    FWPM_FILTER0 filter{};
    filter.filterKey = key;
    filter.displayData.name = const_cast<wchar_t*>(L"Quiet VPN temporary physical-interface traffic gate");
    filter.layerKey = layer;
    filter.subLayerKey = kGateSublayer;
    filter.providerKey = const_cast<GUID*>(&kGateProvider);
    filter.flags = FWPM_FILTER_FLAG_CLEAR_ACTION_RIGHT | FWPM_FILTER_FLAG_PERSISTENT;
    filter.action.type = FWP_ACTION_BLOCK;
    filter.weight.type = FWP_UINT8;
    filter.weight.uint8 = 15;
    filter.numFilterConditions = static_cast<UINT32>(conditions.size());
    filter.filterCondition = conditions.data();

    return FwpmFilterAdd0(engine, &filter, nullptr, nullptr);
}


static DWORD AddPacketBlockFilter(HANDLE engine, const GUID& layer, const GUID& key,
                                  const NET_LUID& interfaceLuid,
                                  const std::vector<FWP_V4_ADDR_AND_MASK>& allowedV4,
                                  const std::vector<FWP_V6_ADDR_AND_MASK>& allowedV6) {
    std::vector<FWPM_FILTER_CONDITION0> conditions;
    FWPM_FILTER_CONDITION0 local{};
    local.fieldKey = FWPM_CONDITION_IP_LOCAL_INTERFACE;
    local.matchType = FWP_MATCH_EQUAL;
    local.conditionValue.type = FWP_UINT64;
    local.conditionValue.uint64 = const_cast<UINT64*>(&interfaceLuid.Value);
    conditions.push_back(local);

    std::vector<FWP_V4_ADDR_AND_MASK> v4 = allowedV4;
    std::vector<FWP_V6_ADDR_AND_MASK> v6 = allowedV6;
    for (auto& address : v4) {
        FWPM_FILTER_CONDITION0 condition{};
        condition.fieldKey = FWPM_CONDITION_IP_REMOTE_ADDRESS;
        condition.matchType = FWP_MATCH_NOT_EQUAL;
        condition.conditionValue.type = FWP_V4_ADDR_MASK;
        condition.conditionValue.v4AddrMask = &address;
        conditions.push_back(condition);
    }
    for (auto& address : v6) {
        FWPM_FILTER_CONDITION0 condition{};
        condition.fieldKey = FWPM_CONDITION_IP_REMOTE_ADDRESS;
        condition.matchType = FWP_MATCH_NOT_EQUAL;
        condition.conditionValue.type = FWP_V6_ADDR_MASK;
        condition.conditionValue.v6AddrMask = &address;
        conditions.push_back(condition);
    }

    FWPM_FILTER0 filter{};
    filter.filterKey = key;
    filter.displayData.name = const_cast<wchar_t*>(L"Quiet VPN block all physical IP except pre-resolved tunnel endpoints");
    filter.layerKey = layer;
    filter.subLayerKey = kGateSublayer;
    filter.providerKey = const_cast<GUID*>(&kGateProvider);
    filter.flags = FWPM_FILTER_FLAG_CLEAR_ACTION_RIGHT | FWPM_FILTER_FLAG_PERSISTENT;
    filter.action.type = FWP_ACTION_BLOCK;
    filter.weight.type = FWP_UINT8;
    filter.weight.uint8 = 15;
    filter.numFilterConditions = static_cast<UINT32>(conditions.size());
    filter.filterCondition = conditions.data();
    return FwpmFilterAdd0(engine, &filter, nullptr, nullptr);
}


static DWORD DeleteProviderFilters(HANDLE engine) {
    FWPM_PROVIDER0* provider = nullptr;
    DWORD providerStatus = FwpmProviderGetByKey0(engine, &kGateProvider, &provider);
    if (providerStatus == FWP_E_PROVIDER_NOT_FOUND) return ERROR_SUCCESS;
    if (providerStatus != ERROR_SUCCESS) return providerStatus;
    FwpmFreeMemory0(reinterpret_cast<void**>(&provider));
    // Enumerate the global filter set, then select our provider locally.
    // A provider-scoped WFP enumeration can return FWP_E_NEVER_MATCH when
    // the provider exists but has not installed any filters yet (first install).
    HANDLE enumHandle = nullptr;
    DWORD status = FwpmFilterCreateEnumHandle0(engine, nullptr, &enumHandle);
    if (status != ERROR_SUCCESS) return status;
    FWPM_FILTER0** filters = nullptr;
    UINT32 count = 0;
    status = FwpmFilterEnum0(engine, enumHandle, 0xFFFFFFFF, &filters, &count);
    if (status == ERROR_SUCCESS) {
        for (UINT32 i = 0; i < count; ++i) {
            if (!filters[i]->providerKey ||
                !IsEqualGUID(*filters[i]->providerKey, kGateProvider)) continue;
            status = FwpmFilterDeleteByKey0(engine, &filters[i]->filterKey);
            if (status != ERROR_SUCCESS) break;
        }
    }
    if (filters) FwpmFreeMemory0(reinterpret_cast<void**>(&filters));
    FwpmFilterDestroyEnumHandle0(engine, enumHandle);
    return status;
}

static DWORD EnsureProviderAndSublayer(HANDLE engine) {
    FWPM_PROVIDER0* existingProvider = nullptr;
    DWORD status = FwpmProviderGetByKey0(engine, &kGateProvider, &existingProvider);
    if (status == FWP_E_PROVIDER_NOT_FOUND) {
        FWPM_PROVIDER0 provider{};
        provider.providerKey = kGateProvider;
        provider.displayData.name = const_cast<wchar_t*>(L"Quiet VPN persistent handover gate");
        provider.flags = FWPM_PROVIDER_FLAG_PERSISTENT;
        status = FwpmProviderAdd0(engine, &provider, nullptr);
    } else if (status == ERROR_SUCCESS) {
        FwpmFreeMemory0(reinterpret_cast<void**>(&existingProvider));
    }
    if (status != ERROR_SUCCESS) return status;

    FWPM_SUBLAYER0* existingSublayer = nullptr;
    status = FwpmSubLayerGetByKey0(engine, &kGateSublayer, &existingSublayer);
    if (status == FWP_E_SUBLAYER_NOT_FOUND) {
        FWPM_SUBLAYER0 sublayer{};
        sublayer.subLayerKey = kGateSublayer;
        sublayer.providerKey = const_cast<GUID*>(&kGateProvider);
        sublayer.displayData.name = const_cast<wchar_t*>(L"Quiet VPN handover gate");
        sublayer.flags = FWPM_SUBLAYER_FLAG_PERSISTENT;
        sublayer.weight = 0xF000;
        status = FwpmSubLayerAdd0(engine, &sublayer, nullptr);
    } else if (status == ERROR_SUCCESS) {
        FwpmFreeMemory0(reinterpret_cast<void**>(&existingSublayer));
    }
    return status;
}

static DWORD RemovePersistentGate(HANDLE engine) {
    DWORD status = DeleteProviderFilters(engine);
    if (status != ERROR_SUCCESS) return status;
    FWPM_SUBLAYER0* sublayer = nullptr;
    status = FwpmSubLayerGetByKey0(engine, &kGateSublayer, &sublayer);
    if (status == ERROR_SUCCESS) {
        FwpmFreeMemory0(reinterpret_cast<void**>(&sublayer));
        status = FwpmSubLayerDeleteByKey0(engine, &kGateSublayer);
    } else if (status == FWP_E_SUBLAYER_NOT_FOUND) {
        status = ERROR_SUCCESS;
    }
    if (status != ERROR_SUCCESS) return status;
    FWPM_PROVIDER0* provider = nullptr;
    status = FwpmProviderGetByKey0(engine, &kGateProvider, &provider);
    if (status == ERROR_SUCCESS) {
        FwpmFreeMemory0(reinterpret_cast<void**>(&provider));
        status = FwpmProviderDeleteByKey0(engine, &kGateProvider);
    } else if (status == FWP_E_PROVIDER_NOT_FOUND) {
        status = ERROR_SUCCESS;
    }
    return status;
}

static DWORD OpenEngine(HANDLE* engine) {
    FWPM_SESSION0 session{};
    session.displayData.name = const_cast<wchar_t*>(L"Quiet VPN persistent handover session");
    return FwpmEngineOpen0(nullptr, RPC_C_AUTHN_WINNT, nullptr, &session, engine);
}

int wmain(int argc, wchar_t** argv) {
    if (argc == 2 && std::wstring(argv[1]) == L"cleanup") {
        HANDLE cleanupEngine = nullptr;
        DWORD cleanupStatus = OpenEngine(&cleanupEngine);
        if (cleanupStatus == ERROR_SUCCESS) {
            cleanupStatus = RemovePersistentGate(cleanupEngine);
            FwpmEngineClose0(cleanupEngine);
        }
        return cleanupStatus == ERROR_SUCCESS ? 0 : Fail(L"cleanup persistent WFP gate", cleanupStatus);
    }
    if (argc < 8 || std::wstring(argv[1]) != L"install")
        return Fail(L"usage: quietvpn-wfp-gate.exe install --interface-index N --allow EXE --allow-ip ADDRESS | cleanup", ERROR_INVALID_PARAMETER);

    std::vector<DWORD> interfaceIndices;
    std::vector<std::wstring> allowedPaths;
    std::vector<std::wstring> allowedAddresses;
    for (int i = 2; i < argc; ++i) {
        const std::wstring arg(argv[i]);
        if (arg == L"--interface-index" && i + 1 < argc) {
            interfaceIndices.push_back(static_cast<DWORD>(_wtoi(argv[++i])));
        } else if (arg == L"--allow" && i + 1 < argc) {
            allowedPaths.emplace_back(argv[++i]);
        } else if (arg == L"--allow-ip" && i + 1 < argc) {
            allowedAddresses.emplace_back(argv[++i]);
        } else {
            return Fail(L"invalid argument", ERROR_INVALID_PARAMETER);
        }
    }
    if (interfaceIndices.empty() || allowedPaths.empty() || allowedAddresses.empty())
        return Fail(L"missing interface, allowed engine, or tunnel endpoint", ERROR_INVALID_PARAMETER);

    std::vector<FWP_V4_ADDR_AND_MASK> allowedV4;
    std::vector<FWP_V6_ADDR_AND_MASK> allowedV6;
    for (const auto& text : allowedAddresses) {
        IN_ADDR v4{};
        if (InetPtonW(AF_INET, text.c_str(), &v4) == 1) {
            FWP_V4_ADDR_AND_MASK mask{};
            mask.addr = v4.S_un.S_addr;
            mask.mask = 0xFFFFFFFF;
            allowedV4.push_back(mask);
            continue;
        }
        IN6_ADDR v6{};
        if (InetPtonW(AF_INET6, text.c_str(), &v6) == 1) {
            FWP_V6_ADDR_AND_MASK mask{};
            memcpy(mask.addr, &v6, sizeof(mask.addr));
            mask.prefixLength = 128;
            allowedV6.push_back(mask);
            continue;
        }
        return Fail(L"invalid --allow-ip address", ERROR_INVALID_PARAMETER);
    }

    std::vector<NET_LUID> interfaceLuids;
    for (const auto index : interfaceIndices) {
        NET_LUID luid{};
        const DWORD convertStatus = ConvertInterfaceIndexToLuid(index, &luid);
        if (convertStatus != NO_ERROR) return Fail(L"ConvertInterfaceIndexToLuid", convertStatus);
        interfaceLuids.push_back(luid);
    }
    DWORD status = ERROR_SUCCESS;

    std::vector<FWP_BYTE_BLOB*> appIds;
    for (const auto& path : allowedPaths) {
        FWP_BYTE_BLOB* appId = nullptr;
        status = FwpmGetAppIdFromFileName0(path.c_str(), &appId);
        if (status != ERROR_SUCCESS) {
            for (auto* item : appIds) FwpmFreeMemory0(reinterpret_cast<void**>(&item));
            return Fail(L"FwpmGetAppIdFromFileName0", status);
        }
        appIds.push_back(appId);
    }

    HANDLE engine = nullptr;
    status = OpenEngine(&engine);
    if (status != ERROR_SUCCESS) {
        for (auto* item : appIds) FwpmFreeMemory0(reinterpret_cast<void**>(&item));
        return Fail(L"FwpmEngineOpen0 (run Quiet VPN as administrator)", status);
    }

    bool transaction = false;
    status = FwpmTransactionBegin0(engine, 0);
    if (status == ERROR_SUCCESS) transaction = true;

    if (status == ERROR_SUCCESS) status = EnsureProviderAndSublayer(engine);
    if (status == ERROR_SUCCESS) status = DeleteProviderFilters(engine);
    for (size_t i = 0; status == ERROR_SUCCESS && i < interfaceLuids.size(); ++i) {
        GUID v4Key = kGateV4;
        GUID v6Key = kGateV6;
        v4Key.Data1 ^= interfaceIndices[i];
        v6Key.Data1 ^= interfaceIndices[i];
        status = AddBlockFilter(engine, FWPM_LAYER_ALE_AUTH_CONNECT_V4, v4Key, interfaceLuids[i], appIds);
        if (status == ERROR_SUCCESS)
            status = AddBlockFilter(engine, FWPM_LAYER_ALE_AUTH_CONNECT_V6, v6Key, interfaceLuids[i], appIds);
        GUID packetV4Key = kGateV4; packetV4Key.Data1 ^= (interfaceIndices[i] + 0x10000); packetV4Key.Data2 ^= 0x100;
        GUID packetV6Key = kGateV6; packetV6Key.Data1 ^= (interfaceIndices[i] + 0x10000); packetV6Key.Data2 ^= 0x100;
        if (status == ERROR_SUCCESS)
            status = AddPacketBlockFilter(engine, FWPM_LAYER_OUTBOUND_IPPACKET_V4, packetV4Key, interfaceLuids[i], allowedV4, {});
        if (status == ERROR_SUCCESS)
            status = AddPacketBlockFilter(engine, FWPM_LAYER_OUTBOUND_IPPACKET_V6, packetV6Key, interfaceLuids[i], {}, allowedV6);
    }
    if (status == ERROR_SUCCESS) {
        status = FwpmTransactionCommit0(engine);
        if (status == ERROR_SUCCESS) transaction = false;
    }
    if (transaction) FwpmTransactionAbort0(engine);
    for (auto* item : appIds) FwpmFreeMemory0(reinterpret_cast<void**>(&item));
    if (status != ERROR_SUCCESS) {
        FwpmEngineClose0(engine);
        return Fail(L"install WFP filters", status);
    }

    // Persistent filters survive helper/UI crashes. Normal release explicitly deletes
    // them; startup cleanup removes any stale gate left by an interrupted session.
    std::wcout << L"READY" << std::endl;
    std::wstring command;
    for (;;) {
        if (std::getline(std::wcin, command)) {
            if (command == L"release") break;
        } else {
            // EOF means the UI crashed or its pipe was closed unexpectedly.
            // Do not interpret that as permission to release the persistent gate.
            std::wcin.clear();
            Sleep(1000);
        }
    }
    status = FwpmTransactionBegin0(engine, 0);
    if (status == ERROR_SUCCESS) {
        status = RemovePersistentGate(engine);
        if (status == ERROR_SUCCESS) status = FwpmTransactionCommit0(engine);
        else FwpmTransactionAbort0(engine);
    }
    FwpmEngineClose0(engine);
    return status == ERROR_SUCCESS ? 0 : Fail(L"release persistent WFP gate", status);
}
