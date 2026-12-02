import { BadRequestException, Injectable, Logger } from '@nestjs/common';
import { InjectRepository } from '@nestjs/typeorm';
import { Repository } from 'typeorm';

import {
  aiEngine,
  memoryStore,
} from '../../../common/legacy/legacy-modules';
import { AIUsage } from '../../../database/entities/ai.entity';
import { detectLanguage } from '../../../language';
import { StylistContextService } from './context.service';
import { StylistConversationService } from './conversation.service';

// Make sure this import path points to where your GeminiStylistService actually lives
// If it's in the same folder, it's './stylist.service'
import { GeminiStylistService } from './gemini.service'; 

@Injectable()
export class StylistChatService {
  private readonly logger = new Logger(StylistChatService.name);

  constructor(
    @InjectRepository(AIUsage)
    private readonly usageRepo: Repository<AIUsage>,
    private readonly conversationService: StylistConversationService,
    private readonly contextService: StylistContextService,
    private readonly geminiStylistService: GeminiStylistService, // <--- Injected here
  ) {}

  async chat(userId: string, body: Record<string, any>) {
    const started = Date.now();
    const { message = '', history = [], conversationId } = body || {};
    if (!String(message).trim()) {
      throw new BadRequestException('message is required.');
    }

    // 1. Assemble Context (gets wardrobe, weather, style profile)
    const ctx = await this.contextService.assembleContext(userId, message);
    const language =
      body?.language === 'ar' || body?.language === 'en'
        ? body.language
        : detectLanguage(message);
        
    let source = 'rules';
    let reply = '';
    let intent = 'chat';
    let followUp: any = null;
    let constraints: any = { colors: [], styles: [], avoid: [] };
    let occasion = ctx.occasion;
    let tokens: unknown;
    let memoryNotes: string | null = null;

    const serverHistory = history.length
      ? history
      : await this.conversationService.recallTurns(userId, conversationId);

    // 2. Call Gemini
    try {
      const generated = await this.geminiStylistService.chat({
        message,
        // Map your history to the format Gemini expects
        history: serverHistory.map((t: any) => ({
          role: t.fromUser ? 'user' : 'assistant',
          text: t.text,
        })),
        wardrobe: ctx.shortlist, // Pass the wardrobe so Gemini can pick IDs!
      });

      if (generated.success && generated.parsed) {
        reply = generated.reply;
        source = 'gemini';
        intent = generated.parsed.intent || 'chat';
        
        // Extract the selected IDs and build the full outfit object!
        const selectedIds = generated.parsed.entities?.selectedItemIds || [];
        if (selectedIds.length > 0) {
          ctx.outfit = this.contextService.buildOutfitFromIds(selectedIds, ctx, { occasion }) as any;
        }
      }
    } catch (e) {
      this.logger.warn(`Gemini chat failed: ${(e as Error).message}`);
      // Fallback to rule engine below
    }

    // 3. Fallback to Rule Engine if Gemini failed
    if (!reply) {
      const fallback = aiEngine.chatReply(message, {
        wardrobe: ctx.wardrobe,
        weather: ctx.weather,
        styleProfile: ctx.styleProfile,
        memory: ctx.memory,
        language,
      });
      reply = fallback.text;
      intent = fallback.intent || 'chat';
      occasion = String(fallback.occasion) || occasion;
      ctx.outfit = (fallback.outfit || null) as any;
      const fbConstraints = (fallback as { constraints?: { colors: unknown[]; styles: unknown[]; avoid: unknown[] } })?.constraints;
      if (!constraints.colors.length && fbConstraints) {
        constraints = fbConstraints;
      }
    }

    // 4. Learn, Save, and Track
    const outfit = ctx.outfit || null;
    const memoryDb = await this.contextService.readMemoriesDb(userId);
    if (this.contextService.learnTurn(memoryDb, userId, message, memoryNotes)) {
      await this.contextService.writeMemoriesDb(userId, memoryDb);
    }

    await this.conversationService.saveConversation(userId, conversationId, message, reply, outfit?.itemIds || []);
    await this.trackAi('chat', Date.now() - started, { source, tokens, userId });

    return {
      reply,
      language,
      outfit,
      followUp,
      intent,
      occasion,
      constraints,
      weather: ctx.weather,
      memory: {
        confidence: memoryStore.confidence(ctx.memory),
        digest: memoryStore.digest(ctx.memory),
      },
      conversationId: conversationId || null,
      source,
    };
  }

  private async trackAi(endpoint: string, ms: number, extra: Record<string, unknown> = {}): Promise<void> {
    const row = this.usageRepo.create({
      userId: (extra as any).userId ?? null,
      endpoint: String(endpoint ?? 'unknown'),
      latencyMs: Number(ms) || 0,
      tokens:
        extra.tokens && typeof extra.tokens === 'object'
          ? (Number((extra.tokens as any).prompt) || 0) +
            (Number((extra.tokens as any).completion) || 0)
          : Number(extra.tokens) || 0,
      createdAt: new Date(),
      metadata: { ...extra },
    });
    await this.usageRepo.save(row);
  }
}