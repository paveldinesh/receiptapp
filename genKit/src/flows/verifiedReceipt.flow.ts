import { z } from 'zod';
import { ai } from '../genkit.config';

export const VerifiedReceiptInputSchema = z.object({
  imageBase64: z.string().describe('Base64 encoded JPEG of receipt, max 1024px wide'),
  ocrText: z.string().describe('Draft OCR text from on-device recognition'),
});

export const VerifiedReceiptOutputSchema = z.object({
  merchant: z.string().nullable(),
  date: z.string().nullable().describe('YYYY-MM-DD or null'),
  invoiceNumber: z.string().nullable(),
  lineItems: z.array(
    z.object({
      name: z.string(),
      quantity: z.number(),
      rate: z.number(),
      amount: z.number(),
    }),
  ),
  subtotal: z.number().nullable(),
  tax: z.number().nullable(),
  roundOff: z.number().nullable(),
  total: z.number().nullable(),
  currency: z.string().nullable(),
});

export const verifiedReceiptFlow = ai.defineFlow(
  {
    name: 'verifiedReceiptFlow',
    inputSchema: VerifiedReceiptInputSchema,
    outputSchema: VerifiedReceiptOutputSchema,
  },
  async ({ imageBase64, ocrText }) => {
    const { output } = await ai.generate({
      model: 'googleai/gemini-2.5-flash-lite',
      prompt: [
        {
          text:
            'Copy values exactly as printed. Use null if not printed. Never guess or compute a missing value. Dates are DD/MM/YYYY.\n\nDraft OCR text:\n' +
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
