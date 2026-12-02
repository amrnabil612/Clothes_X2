import { Injectable, Logger } from '@nestjs/common';
import { ConfigService } from '@nestjs/config';
import { GoogleGenerativeAI, SchemaType, type ResponseSchema } from '@google/generative-ai';
import { plainToInstance } from 'class-transformer';
import { validate } from 'class-validator';
import {
  CHAT_RESPONSE_SCHEMA, 
  CHAT_SYSTEM_PROMPT, 
  OUTFIT_SYSTEM_PROMPT,
  buildOutfitUserPrompt, 
  WardrobeItemLite, 
  WeatherData, 
  StyleProfile,
} from '../prompts/stylist.prompts';
import {
  ChatRequestDto, 
  ChatResponseDto, 
  OutfitResponseDto, 
  ParsedChatDto,
} from '../dto/stylist.dto';
import { StylistService } from '../stylist.service';

const OUTFIT_SCHEMA: ResponseSchema = {
  type: SchemaType.OBJECT,
  properties: {
    pieces: {
      type: SchemaType.ARRAY,
      items: {
        type: SchemaType.OBJECT,
        properties: {
          itemId: { type: SchemaType.STRING },
          role: { type: SchemaType.STRING, format: 'enum',
                  enum: ['top', 'bottom', 'dress', 'shoes', 'outerwear', 'accessory'] },
        },
        required: ['itemId', 'role'],
      },
    },
    stylistComment: { type: SchemaType.STRING },
    missingPieces: { type: SchemaType.ARRAY, items: { type: SchemaType.STRING } },
  },
  required: ['pieces', 'stylistComment', 'missingPieces'],
};

const CHAT_MAX_WORDS = 30;

@Injectable()
export class GeminiStylistService {
  private readonly logger = new Logger(StylistService.name);
  private readonly genAI: GoogleGenerativeAI | null;
  private readonly modelName: string;

  constructor(config: ConfigService) {
    const key = config.get<string>('GEMINI_API_KEY');
    this.modelName = config.get<string>('GEMINI_MODEL') ?? 'gemini-2.5-flash';
    this.genAI = key ? new GoogleGenerativeAI(key) : null;
    if (!key) this.logger.warn('GEMINI_API_KEY missing: stylist AI disabled, fallbacks will be used');
  }

  /* ------------------------------ OUTFIT ------------------------------ */

  async generateOutfit(args: {
    profile: StyleProfile;
    weather: WeatherData | null;
    items: WardrobeItemLite[];
    occasion?: string;
    userRequest?: string;
  }): Promise<OutfitResponseDto> {
    if (!this.genAI) return this.outfitFallback('AI stylist is not configured');
    if (!args.items.length) return this.outfitFallback('Your wardrobe is empty');

    try {
      const model = this.genAI.getGenerativeModel({
        model: this.modelName,
        systemInstruction: OUTFIT_SYSTEM_PROMPT,
        generationConfig: {
          responseMimeType: 'application/json',
          responseSchema: OUTFIT_SCHEMA,
          temperature: 0.7,        // some creativity for outfits
          maxOutputTokens: 1024,   // 2.5 models spend part of this on thinking; keep headroom
        },
      });

      const result = await model.generateContent(
        buildOutfitUserPrompt(args as Parameters<typeof buildOutfitUserPrompt>[0]),
      );
      const raw = JSON.parse(result.response.text());

      // Anti-hallucination: keep only IDs that really exist in this user's wardrobe.
      const valid = new Set(args.items.map((i) => String(i.id)));
      const pieces = (Array.isArray(raw.pieces) ? raw.pieces : []).filter(
        (p: any) => p && valid.has(String(p.itemId)),
      );
      const dropped = (raw.pieces?.length ?? 0) - pieces.length;

      return {
        success: pieces.length > 0,
        pieces,
        stylistComment: String(raw.stylistComment ?? '').trim(),
        missingPieces: Array.isArray(raw.missingPieces) ? raw.missingPieces : [],
        warnings: dropped > 0 ? [`${dropped} suggested item(s) were not in the wardrobe and were removed`] : [],
      };
    } catch (e) {
      this.logger.warn(`outfit generation failed: ${(e as Error).message}`);
      return this.outfitFallback('Stylist is unavailable right now');
    }
  }

  /* -------------------------------- CHAT -------------------------------- */

  async chat(dto: ChatRequestDto & { wardrobe?: any[] }): Promise<ChatResponseDto> {
    if (!this.genAI) return this.chatFallback('AI stylist is not configured');

    try {
      const model = this.genAI.getGenerativeModel({
        model: this.modelName,
        systemInstruction: CHAT_SYSTEM_PROMPT,
        generationConfig: {
          responseMimeType: 'application/json',
          responseSchema: CHAT_RESPONSE_SCHEMA,
          temperature: 0.3,       // parsing wants determinism; wit still comes through
          maxOutputTokens: 768,   // not too low: truncated JSON = parse failure
        },
      });

      const history = (dto.history ?? []).map((t) => ({
        role: t.role === 'user' ? 'user' : 'model',
        parts: [{ text: t.text }],
      }));
      const chat = model.startChat({ history });
      const result = await chat.sendMessage(dto.message);

      const parsed = await this.validateChat(JSON.parse(result.response.text()));
      parsed.reply = this.clampWords(parsed.reply, CHAT_MAX_WORDS);

      return { success: true, reply: parsed.reply, parsed, warnings: [] };
    } catch (e) {
      this.logger.warn(`chat failed: ${(e as Error).message}`);
      return this.chatFallback('Stylist is unavailable right now');
    }
  }

  /** Schema-shaped is not the same as valid: check it before the backend acts on it. */
  private async validateChat(raw: unknown): Promise<ParsedChatDto> {
    const instance = plainToInstance(ParsedChatDto, raw);
    const errors = await validate(instance, { whitelist: true, forbidUnknownValues: true });
    if (errors.length) {
      throw new Error(`invalid chat JSON: ${errors.map((e) => e.property).join(', ')}`);
    }
    return instance;
  }

  /** Last line of defence for brevity. Cuts at a word boundary, ends cleanly. */
  private clampWords(text: string, max: number): string {
    const words = text.trim().split(/\s+/);
    if (words.length <= max) return text.trim();
    return words.slice(0, max).join(' ').replace(/[,;:\-–]+$/, '') + '…';
  }

  private outfitFallback(reason: string): OutfitResponseDto {
    return { success: false, pieces: [], stylistComment: '', missingPieces: [], warnings: [reason] };
  }

  private chatFallback(reason: string): ChatResponseDto {
    return { success: false, reply: "I'm having a moment, try again shortly.", warnings: [reason] };
  }
}
