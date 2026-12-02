import { Type } from 'class-transformer';
import {
  ArrayMaxSize, IsArray, IsBoolean, IsIn, IsNumber, IsOptional, IsString,
  Max, MaxLength, Min, MinLength, ValidateNested,
} from 'class-validator';
import { ApiProperty, ApiPropertyOptional } from '@nestjs/swagger';
import { CHAT_INTENTS, ChatIntent } from '../prompts/stylist.prompts';

/* ------------------------- parsed Gemini output (validated) ------------------------- */

export class ParsedItemEntity {
  @IsOptional() @IsString() category?: string | null;
  @IsOptional() @IsString() color?: string | null;
  @IsOptional() @IsString() material?: string | null;
  @IsOptional() @IsString() pattern?: string | null;
}

export class ParsedEntities {
  @IsArray() @ArrayMaxSize(10)
  @ValidateNested({ each: true }) @Type(() => ParsedItemEntity)
  items!: ParsedItemEntity[];
  @IsArray() @IsString({ each: true })
  selectedItemIds!: string[];
}

export class ParsedConstraints {
  @IsOptional() @IsString() occasion?: string | null;
  @IsOptional() @IsIn(['casual', 'smart_casual', 'formal']) formality?: string | null;
  @IsOptional() @IsString() weatherCondition?: string | null;
  @IsOptional() @IsNumber() @Min(-60) @Max(60) temperatureC?: number | null;
  @IsOptional() @IsIn(['light', 'medium', 'warm']) warmthRequired?: string | null;
  @IsOptional() @IsBoolean() waterproof?: boolean | null;
  @IsArray() @IsString({ each: true }) colorsToAvoid!: string[];
  @IsArray() @IsString({ each: true }) styles!: string[];
}

export class ParsedChatDto {
  @IsIn(CHAT_INTENTS as unknown as string[]) intent!: ChatIntent;
  @IsNumber() @Min(0) @Max(1) intentConfidence!: number;

  @ValidateNested() @Type(() => ParsedEntities) entities!: ParsedEntities;
  @ValidateNested() @Type(() => ParsedConstraints) constraints!: ParsedConstraints;

  // Hard backstop for Step 3. The prompt asks for brevity; this enforces a ceiling.
  @IsString() @MinLength(1) @MaxLength(300) reply!: string;
}

/* ------------------------------- request / response -------------------------------- */

export class ChatTurnDto {
  @IsIn(['user', 'assistant']) role!: 'user' | 'assistant';
  @IsString() @MaxLength(500) text!: string;
}

export class ChatRequestDto {
  @ApiProperty({ example: 'I need a warm jacket for a rainy day' })
  @IsString() @MinLength(1) @MaxLength(500)
  message!: string;

  @ApiPropertyOptional({ type: [ChatTurnDto] })
  @IsOptional() @IsArray() @ArrayMaxSize(6)
  @ValidateNested({ each: true }) @Type(() => ChatTurnDto)
  history?: ChatTurnDto[];
}

export class ChatResponseDto {
  success!: boolean;
  reply!: string;
  parsed?: ParsedChatDto;
  warnings!: string[];
}

export class GenerateOutfitRequestDto {
  @IsOptional() @IsString() @MaxLength(100) occasion?: string;
  @IsOptional() @IsString() @MaxLength(300) request?: string;
  @IsOptional() @IsNumber() lat?: number;
  @IsOptional() @IsNumber() lon?: number;
}

export class OutfitPieceDto {
  itemId!: string;
  role!: string; // "top" | "bottom" | "shoes" | "outerwear" | "accessory"
}

export class OutfitResponseDto {
  success!: boolean;
  pieces!: OutfitPieceDto[];
  stylistComment!: string;
  missingPieces!: string[];
  warnings!: string[];
}