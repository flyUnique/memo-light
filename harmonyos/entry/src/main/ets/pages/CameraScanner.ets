import { common } from '@kit.AbilityKit';
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit';
import { scanBarcode, scanCore } from '@kit.ScanKit';

export function canScanInvitations(): boolean {
  return deviceInfo.deviceType !== '2in1' && canIUse('SystemCapability.Multimedia.Scan.ScanBarcode');
}

export async function scanInvitation(context: common.UIAbilityContext): Promise<string> {
  if (!canScanInvitations()) throw new Error('Scanner unavailable');
  const options: scanBarcode.ScanOptions = { scanTypes: [scanCore.ScanType.QR_CODE] };
  try {
    const result = await scanBarcode.startScanForResult(context, options);
    return result.originalValue;
  } catch (error) {
    if ((error as BusinessError).code === 1000500002) return '';
    throw new Error('Scan failed');
  }
}
