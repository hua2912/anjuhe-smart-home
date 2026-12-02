/*
 * Copyright (c) 2024 iSoftStone Education Co., Ltd.
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

#include "rtdUri.h"
#include <string.h>
#include "rtdTypes.h"

static RTDUriTypeStr uri;

uint8_t addRtdUriRecord(const NDEFDataStr *ndef, RTDUriTypeStr *uriType)
{
    uriType->type = ((RTDUriTypeStr*) ndef->specificRtdData)->type;
    
    return 1;
}

void prepareUrihttp(NDEFDataStr *data, RecordPosEnu position, uint8_t *text)
{
    data->ndefPosition = position;
    data->rtdType = RTD_URI;
    data->rtdPayload = text;
    data->rtdPayloadlength = strlen((const char *)text);
    
    /* 原厂这里写的是 httpWWW（前缀码 0x01 = "http://www."），
     * 我们写的是纯 IP（如 192.168.2.35），手机读出来会变成
     * "http://www.192.168.2.35" 打不开。
     * 改用 http（前缀码 0x03 = "http://"），payload 里只放 IP 即可。 */
    uri.type = http;
    data->specificRtdData = &uri;
}
