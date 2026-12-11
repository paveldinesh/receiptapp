import { z } from 'zod';
import { ai } from '../genkit.config';

export const MAX_IMAGE_BYTES = 500 * 1024;
export const MAX_IMAGE_LONG_SIDE = 1600;

export function getImageDimensions(buf: Buffer): { width: number; height: number } | null {
  if (buf.length < 24) return null;
  // PNG signature
  if (buf[0] === 0x89 && buf[1] === 0x50 && buf[2] === 0x4e && buf[3] === 0x47) {
    return {
      width: buf.readUInt32BE(16),
      height: buf.readUInt32BE(20),
    };
  }
  // JPEG SOI
  if (buf[0] === 0xff && buf[1] === 0xd8) {
    let offset = 2;
    while (offset + 9 < buf.length) {
      if (buf[offset] !== 0xff) break;
      const marker = buf[offset + 1];
      const len = buf.readUInt16BE(offset + 2);
      if (marker >= 0xc0 && marker <= 0xc3) {
        return {
          height: buf.readUInt16BE(offset + 5),
          width: buf.readUInt16BE(offset + 7),
        };
      }
      if (len < 2) break;
      offset += 2 + len;
    }
  }
  return null;
}

export function validateReceiptImage(imageBase64: string): void {
  const buf = Buffer.from(imageBase64, 'base64');
  if (buf.length > MAX_IMAGE_BYTES) {
    throw new Error('Image exceeds 500KB limit');
  }
  const dims = getImageDimensions(buf);
  if (dims && (dims.width > MAX_IMAGE_LONG_SIDE || dims.height > MAX_IMAGE_LONG_SIDE)) {
    throw new Error('Image exceeds 1600px limit');
  }
}

export const VerifiedReceiptInputSchema = z.object({
  imageBase64: z.string().describe('Base64 encoded JPEG of receipt, max 1600px long side and 500KB'),
  ocrText: z.string().describe('Draft OCR text from on-device recognition'),
});

export const VerifiedReceiptOutputSchema = z.object({
  bill_type: z.string().nullable(),
  total_amount: z.number().nullable(),
  amount_in_words: z.string().nullable(),
  items: z.array(
    z.object({
      name: z.string(),
      amount: z.number().nullable(),
    }),
  ),
  date: z.string().nullable().describe('YYYY-MM-DD or null'),
  confidence: z.object({
    bill_type: z.number().min(0).max(1),
    total_amount: z.number().min(0).max(1),
    amount_in_words: z.number().min(0).max(1),
    items: z.number().min(0).max(1),
    date: z.number().min(0).max(1),
  }),
});

export const verifiedReceiptFlow = ai.defineFlow(
  {
    name: 'verifiedReceiptFlow',
    inputSchema: VerifiedReceiptInputSchema,
    outputSchema: VerifiedReceiptOutputSchema,
  },
  async ({ imageBase64, ocrText }) => {
    validateReceiptImage(imageBase64);

    const { output } = await ai.generate({
      model: 'googleai/gemini-2.5-flash-lite',
      config: {
        maxOutputTokens: 600,
        thinkingConfig: { thinkingBudget: 0 },
      },
      prompt: [
        {
          text:
            'Extract receipt fields. Copy values exactly as printed; use null if not visible. Dates are DD/MM/YYYY -> return YYYY-MM-DD. Return only bill_type, total_amount, amount_in_words, items [{name, amount}], date, and confidence (0-1) per field.\n\nOCR:\n' +
            ocrText,
        },
        {
          media: {
            url: `data:image/jpeg;base64,${imageBase64}`,
            contentType: 'image/jpeg',
          },
        },
      ],
      output: { schema: VerifiedReceiptOutputSchema },
    });

    if (!output) {
      throw new Error('Model returned empty output for verifiedReceiptFlow');
    }
    return output;
  },
);
