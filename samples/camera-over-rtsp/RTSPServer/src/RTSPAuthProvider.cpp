// Copyright (c) Microsoft Corporation. All rights reserved.
// Licensed under the MIT license. See LICENSE file in the project root for more information

#include <pch.h>
#include "RTSPDigestAuth.h"

using namespace winrt::Windows::Security;
using namespace winrt::Windows::Security::Credentials;
using namespace winrt::Windows::Foundation::Collections;
using namespace Cryptography::Core;
using namespace Cryptography;

class CAuthProvider : public winrt::implements<CAuthProvider, IRTSPAuthProvider, IRTSPAuthProviderCredStore>
{
public:

    STDMETHODIMP GetNewAuthSessionMessage(HSTRING* pAuthSessionMessage) override try
    {
        winrt::check_pointer(pAuthSessionMessage);
        std::string authString;
        if ((m_authType == AuthType::Both) || (m_authType == AuthType::Basic))
        {
            authString = "WWW-Authenticate: Basic realm=\"BeyondTheWall\", charset=\"UTF-8\"\r\n";
        }
        auto buf = Cryptography::CryptographicBuffer::GenerateRandom(24);
        *((uint64_t*)(buf.data() + 16)) = MFGetSystemTime();
        auto nonce = Cryptography::CryptographicBuffer::EncodeToHexString(buf);
        if ((m_authType == AuthType::Both) || (m_authType == AuthType::Digest))
        {
            authString += RTSPDigestAuth::Challenge(winrt::to_string(nonce));
        }

        *pAuthSessionMessage = reinterpret_cast<HSTRING> (winrt::detach_abi(winrt::to_hstring(authString)));
        return S_OK;
    }HRESULT_EXCEPTION_BOUNDARY_FUNC

    STDMETHODIMP Authorize(LPCWSTR authResp, LPCWSTR authSesMsg, LPCWSTR mthd) override try
    {
        winrt::check_pointer(authResp);
        winrt::check_pointer(authSesMsg);
        winrt::check_pointer(mthd);
        bool result = false;
        auto authResponse = winrt::to_string(authResp);
        auto authSessionMessage = winrt::to_string(authSesMsg);
        auto method = winrt::to_string(mthd);
        std::string scheme, value;
        if (!RTSPDigestAuth::ReadHeader(authResponse, "Authorization:", scheme, value))
        {
            winrt::check_win32(ERROR_INVALID_PASSWORD);
        }

        if (scheme == "digest" && m_authType != AuthType::Basic)
        {
            RTSPDigestAuth::Parameters digest;
            if (!RTSPDigestAuth::ReadDigest(authResponse, authSessionMessage, digest))
            {
                winrt::check_win32(ERROR_INVALID_PASSWORD);
            }
            auto username = digest.at("username");
            auto vault = PasswordVault();

            PasswordCredential cred = nullptr;
            if (!username.empty())
            {
                try
                {
                    cred = vault.Retrieve(m_resourceName, winrt::to_hstring(username));
                }
                catch (winrt::hresult_error const& ex) // not-so-elegant hack- vault.Retrieve throws if user is not found.
                {
                    (ex);
                    cred = nullptr;
                }
            }
            if (cred)
            {
                cred.RetrievePassword();
                // Hash state belongs to this request, not to concurrent sessions sharing the provider.
                auto hash = HashAlgorithmProvider::OpenAlgorithm(HashAlgorithmNames::Sha256()).CreateHash();
                result = RTSPDigestAuth::VerifyDigest(digest, winrt::to_string(cred.Password()), method,
                    [&hash](const std::string& input)
                    {
                        hash.Append(CryptographicBuffer::ConvertStringToBinary(winrt::to_hstring(input), BinaryStringEncoding::Utf8));
                        return winrt::to_string(CryptographicBuffer::EncodeToHexString(hash.GetValueAndReset()));
                    });
            }
        }
        else if (scheme == "basic" && m_authType != AuthType::Digest)
        {
            auto received = CryptographicBuffer::DecodeFromBase64String(winrt::to_hstring(value));
            auto strReceveid = CryptographicBuffer::ConvertBinaryToString(BinaryStringEncoding::Utf8, received);
            auto strR = winrt::to_string(strReceveid);
            auto idx = strR.rfind(":");
            std::string username, password;
            if (idx != std::string::npos)
            {
                idx++;
                password = strR.substr(idx);
            }
            idx = strR.find(":");
            if (idx != std::string::npos)
            {
                username = strR.substr(0, idx);
            }
            auto vault = PasswordVault();
            PasswordCredential cred = nullptr;
            if (!username.empty())
            {
                try
                {
                    cred = vault.Retrieve(m_resourceName, winrt::to_hstring(username));
                }
                catch (winrt::hresult_error const& ex) // not-so-elegant hack- vault.Retrieve throws if user is not found.
                {
                    (ex);
                    cred = nullptr;
                }
            }
            bool match = false;
            if (cred)
            {
                cred.RetrievePassword();
                match = (cred.Password() == winrt::to_hstring(password));
            }
            result = match;
        }

        if (!result)
        {
            winrt::check_win32(ERROR_INVALID_PASSWORD);
        }
        return S_OK;
    }HRESULT_EXCEPTION_BOUNDARY_FUNC

    STDMETHODIMP AddUser(LPCWSTR userName, LPCWSTR password) override try
    {
        winrt::check_pointer(userName);
        winrt::check_pointer(password);
        auto vault = PasswordVault();
        auto cr = PasswordCredential(m_resourceName, userName, winrt::hstring(password));
        vault.Add(cr);
        return S_OK;
    }HRESULT_EXCEPTION_BOUNDARY_FUNC

    STDMETHODIMP RemoveUser(LPCWSTR userName) override try
    {
        winrt::check_pointer(userName);
        auto vault = PasswordVault();
        auto creds = vault.FindAllByUserName(userName);
        for (auto cred : creds)
        {
            if (cred.Resource() == m_resourceName)
            {
                vault.Remove(cred);
                break;
            }
        }
        return S_OK;
    }HRESULT_EXCEPTION_BOUNDARY_FUNC

    static IRTSPAuthProvider* CreateInstance(AuthType authtype, winrt::hstring resourceName)
    {
        return new CAuthProvider(authtype, resourceName);
    }

private:

    CAuthProvider(AuthType authType, winrt::hstring resourceName)
        : m_authType(authType)
        , m_resourceName(resourceName)
    {
    }

    virtual  ~CAuthProvider() = default;

    winrt::hstring m_resourceName;
    AuthType m_authType;
};

RTSPSERVER_API STDMETHODIMP GetAuthProviderInstance(AuthType authType, LPCWSTR resourceName, IRTSPAuthProvider** ppRTSPAuthProvider) try
{
    winrt::check_pointer(ppRTSPAuthProvider);
    *ppRTSPAuthProvider = CAuthProvider::CreateInstance(authType, resourceName);
    return S_OK;
}HRESULT_EXCEPTION_BOUNDARY_FUNC
