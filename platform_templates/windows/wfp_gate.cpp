#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <fwpmu.h>
#include <iphlpapi.h>
#include <netioapi.h>
#include <rpcdce.h>
#include <iostream>
#include <cstdlib>
#include <string>
#include <vector>

#pragma comment(lib, "Fwpuclnt.lib")
#pragma comment(lib, "Iphlpapi.lib")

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
    filter.flags = FWPM_FILTER_FLAG_CLEAR_ACTION_RIGHT;
    filter.action.type = FWP_ACTION_BLOCK;
    filter.weight.type = FWP_UINT8;
    filter.weight.uint8 = 15;
    filter.numFilterConditions = static_cast<UINT32>(conditions.size());
    filter.filterCondition = conditions.data();

    return FwpmFilterAdd0(engine, &filter, nullptr, nullptr);
}

int wmain(int argc, wchar_t** argv) {
    if (argc < 6 || std::wstring(argv[1]) != L"install")
        return Fail(L"usage: quietvpn-wfp-gate.exe install --interface-index N --allow EXE [--allow EXE]", ERROR_INVALID_PARAMETER);

    std::vector<DWORD> interfaceIndices;
    std::vector<std::wstring> allowedPaths;
    for (int i = 2; i < argc; ++i) {
        const std::wstring arg(argv[i]);
        if (arg == L"--interface-index" && i + 1 < argc) {
            interfaceIndices.push_back(static_cast<DWORD>(_wtoi(argv[++i])));
        } else if (arg == L"--allow" && i + 1 < argc) {
            allowedPaths.emplace_back(argv[++i]);
        } else {
            return Fail(L"invalid argument", ERROR_INVALID_PARAMETER);
        }
    }
    if (interfaceIndices.empty() || allowedPaths.empty())
        return Fail(L"missing interface or allowed engine", ERROR_INVALID_PARAMETER);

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

    FWPM_SESSION0 session{};
    session.displayData.name = const_cast<wchar_t*>(L"Quiet VPN temporary fail-closed handover");
    session.flags = FWPM_SESSION_FLAG_DYNAMIC;
    HANDLE engine = nullptr;
    status = FwpmEngineOpen0(nullptr, RPC_C_AUTHN_WINNT, nullptr, &session, &engine);
    if (status != ERROR_SUCCESS) {
        for (auto* item : appIds) FwpmFreeMemory0(reinterpret_cast<void**>(&item));
        return Fail(L"FwpmEngineOpen0 (run Quiet VPN as administrator)", status);
    }

    bool transaction = false;
    status = FwpmTransactionBegin0(engine, 0);
    if (status == ERROR_SUCCESS) transaction = true;

    FWPM_SUBLAYER0 sublayer{};
    sublayer.subLayerKey = kGateSublayer;
    sublayer.displayData.name = const_cast<wchar_t*>(L"Quiet VPN handover gate");
    sublayer.weight = 0xF000;
    if (status == ERROR_SUCCESS) status = FwpmSubLayerAdd0(engine, &sublayer, nullptr);
    for (size_t i = 0; status == ERROR_SUCCESS && i < interfaceLuids.size(); ++i) {
        GUID v4Key = kGateV4;
        GUID v6Key = kGateV6;
        v4Key.Data1 ^= interfaceIndices[i];
        v6Key.Data1 ^= interfaceIndices[i];
        status = AddBlockFilter(engine, FWPM_LAYER_ALE_AUTH_CONNECT_V4, v4Key, interfaceLuids[i], appIds);
        if (status == ERROR_SUCCESS)
            status = AddBlockFilter(engine, FWPM_LAYER_ALE_AUTH_CONNECT_V6, v6Key, interfaceLuids[i], appIds);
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

    // Dynamic-session filters are removed by the BFE when this process exits.
    // The parent releases the gate by closing this process's stdin.
    std::wcout << L"READY" << std::endl;
    std::wstring command;
    while (std::getline(std::wcin, command)) {
        if (command == L"release") break;
    }
    FwpmEngineClose0(engine);
    return 0;
}
