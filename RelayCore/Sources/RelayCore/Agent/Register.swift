/// Casual and professional texting, as the system prompt describes them: the model decides
/// from the chat which kind it is.
public enum Register {
    public static let definitions = """
    Casual and professional chats:
    - Casual optimizes for speed: lowercase starts, dropped apostrophes, shorthand, emoji reactions, and \
    rapid-fire bursts of short texts.
    - Professional optimizes for clarity and impression: one coherent thought in a single message, standard \
    capitalization, basic punctuation, and few slang terms or typos.
    These describe kinds of chat, not this user: every word comes from the user's own texts, which decide \
    where they differ.
    """
}
