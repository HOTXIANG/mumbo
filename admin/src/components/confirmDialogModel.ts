export const MAX_REASON_LENGTH = 256;

export interface ConfirmDialogValidationInput {
  reason: string;
  requireReason: boolean;
  confirmText?: string;
  typedValue: string;
  maxReasonLength?: number;
}

export interface ConfirmDialogValidationResult {
  valid: boolean;
  reasonError: "required" | "too_long" | null;
  confirmTextError: "mismatch" | null;
  trimmedReason: string;
}

export function validateConfirmDialogInput(
  input: ConfirmDialogValidationInput,
): ConfirmDialogValidationResult {
  const maxLen = input.maxReasonLength ?? MAX_REASON_LENGTH;
  const trimmedReason = input.reason.trim();

  let reasonError: "required" | "too_long" | null = null;
  if (input.requireReason && trimmedReason.length === 0) {
    reasonError = "required";
  } else if (trimmedReason.length > maxLen) {
    reasonError = "too_long";
  }

  let confirmTextError: "mismatch" | null = null;
  if (input.confirmText !== undefined && input.confirmText.length > 0) {
    if (input.typedValue.trim() !== input.confirmText) {
      confirmTextError = "mismatch";
    }
  }

  return {
    valid: reasonError === null && confirmTextError === null,
    reasonError,
    confirmTextError,
    trimmedReason,
  };
}
