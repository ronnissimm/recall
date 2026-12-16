# Direct local processing

Open **Settings → AI and updates**. Choose the LM Studio or Ollama loopback endpoint, enter the exact model ID and save. Use structured output for models that can return a complete result in one response. Otherwise the model must support tool calls.

Saving a direct model pauses automatic processing. File a test call manually before enabling processing of the waiting queue. Direct results stay in the recording folder. Existing CLI setups retain their previous access defaults.

The app sends call content to the selected loopback service. Check its own logging and network settings. The access switch does not stop running work, installer downloads, application updates or applications opened by the user.
