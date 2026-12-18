/// Casual and professional texting, as the system prompt describes them: the model decides
/// from the chat which kind it is.
public enum Register {
    public static let definitions = """
    Casual and professional chats:
    - Casual optimizes for speed: short texts, lowercase starts, dropped apostrophes, shorthand and emoji \
    reactions. It's blunt, because the trust is already there: a no is just "cant today" or "nah".
    - Professional optimizes for clarity and impression: one coherent thought in a single message, standard \
    capitalization, basic punctuation, and few slang terms or typos. It softens refusals, requests and bad \
    news, e.g. "Unfortunately I can't make today. Would tomorrow work?"
    These describe kinds of chat, not this user: every word comes from the user's own texts, which decide \
    where they differ.
    """
}
