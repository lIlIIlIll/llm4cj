package llm4cj

import std.collection.{ArrayList, HashSet}

func initialTranscriptTools(transcript: LlmWireTranscript): Array<LlmWireToolDefinition> {
    let seen = HashSet<String>(); let output = ArrayList<LlmWireToolDefinition>()
    for (declaration in transcript.initialContext.tools) {
        if (seen.add(declaration.tool.name)) { output.add(declaration.tool) }
    }
    output.toArray()
}

func transcriptDeclaredNames(transcript: LlmWireTranscript, checks!: RequestCheckSink = RequestCheckSink()): HashSet<String> {
    let names = HashSet<String>()
    for (declaration in transcript.initialContext.tools) { checks.charge(bytes: declaration.tool.name.size); names.add(declaration.tool.name) }
    names
}
