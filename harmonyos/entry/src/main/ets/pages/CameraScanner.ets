import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { scanBarcode, scanCore } from '@kit.ScanKit';

export function canScanInvitations(): boolean {
  return canIUse('SystemCapability.Multimedia.Scan.ScanBarcode');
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
