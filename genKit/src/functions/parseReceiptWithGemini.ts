import { onCall, HttpsError } from 'firebase-functions/v2/https';
import { defineSecret } from 'firebase-functions/params';
import { verifiedReceiptFlow, validateReceiptImage } from '../flows/verifiedReceipt.flow.js';
import { checkAndIncrementDailyLimit, DAILY_LIMIT_ERROR_MESSAGE } from '../limits.js';

const geminiApiKey = defineSecret('GEMINI_API_KEY');

export const parseReceiptWithGemini = onCall(
  {
    secrets: [geminiApiKey],
    enforceAppCheck: true,
    timeoutSeconds: 20,
  },
  async (request) => {
    const uid = request.auth?.uid;
    if (!uid) {
      throw new HttpsError('unauthenticated', 'Authentication is required.');
    }

    const ocrText = (request.data?.text as string | undefined) ?? '';
    const imageBase64 = request.data?.imageBase64 as string | undefined;
    if (!imageBase64) {
      throw new HttpsError('invalid-argument', 'imageBase64 is required.');
    }

    try {
      validateReceiptImage(imageBase64);
    } catch (err: any) {
      throw new HttpsError('invalid-argument', err?.message || 'Invalid receipt image.');
    }

    try {
      checkAndIncrementDailyLimit(uid);
    } catch {
      throw new HttpsError('resource-exhausted', DAILY_LIMIT_ERROR_MESSAGE);
    }

    process.env.GEMINI_API_KEY = geminiApiKey.value();
    return verifiedReceiptFlow({ imageBase64, ocrText });
  },
);
