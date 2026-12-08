import { useEffect, useState } from 'react';
import { Button, SafeAreaView, ScrollView, StyleSheet, Text, TextInput, View } from 'react-native';
import Constants from 'expo-constants';
import { CekatPush, type NotificationOpen, type PushConfiguration, type PushState, type PushSubscription } from '@cekatai/react-native-push';

export default function App() {
  const configuration = Constants.expoConfig?.extra?.cekatConfiguration as PushConfiguration | undefined;
  const iosDelivery = Constants.expoConfig?.extra?.iosDelivery as string | undefined;
  const tokenUrl = Constants.expoConfig?.extra?.identityTokenUrl as string | undefined;
  const [state, setState] = useState<PushState>();
  const [result, setResult] = useState('Ready. Initialize never prompts for notification permission.');
  const [opens, setOpens] = useState<NotificationOpen[]>([]);
  const [displayName, setDisplayName] = useState('');
  const [email, setEmail] = useState('');
  const [phone, setPhone] = useState('');
  const [identityIdentifier, setIdentityIdentifier] = useState('');
  const [hostSession, setHostSession] = useState('');
  const [category, setCategory] = useState('orders');
  const [orderNumber, setOrderNumber] = useState('');
  const [analyticsEnabled, setAnalyticsEnabled] = useState(configuration?.analyticsEnabled ?? true);
  const [attributionEnabled, setAttributionEnabled] = useState(configuration?.attributionEnabled ?? true);

  useEffect(() => {
    let disposed = false;
    const subscriptions: PushSubscription[] = [];
    async function listen() {
      try {
        // Routing listener first preserves native cold-start taps; host must authorize destinations.
        const open = await CekatPush.subscribeNotificationOpens(event => setOpens(previous => [...previous.slice(-15), event]));
        if (disposed) open.remove(); else subscriptions.push(open);
        const states = await CekatPush.subscribeState(setState);
        if (disposed) states.remove(); else subscriptions.push(states);
      } catch { setResult('Native module unavailable. Build a custom Expo development client; Expo Go cannot receive Cekat push.'); }
    }
    void listen();
    return () => { disposed = true; for (const subscription of subscriptions) subscription.remove(); };
  }, []);

  async function run(operation: () => Promise<unknown>) {
    try {
      const value = await operation();
      setResult(typeof value === 'undefined' ? 'Action reported.' : JSON.stringify(value, null, 2));
    } catch (error) { setResult(error instanceof Error ? error.message : 'Operation failed.'); }
  }

  async function verifiedLogin() {
    if (!tokenUrl || !identityIdentifier || !hostSession) throw new Error('Set CEKAT_IDENTITY_TOKEN_URL and enter a real host account/session. Never put a signing key in this app.');
    let cachedToken: string | null = null;
    // Capture this account/session, so later UI edits cannot change an in-flight provider.
    const account = identityIdentifier;
    const session = hostSession;
    return CekatPush.identifyVerified({
      identityIdentifier: account,
      async identityToken() {
        if (cachedToken) return cachedToken;
        const response = await fetch(tokenUrl, {
          method: 'POST',
          headers: { Authorization: `Bearer ${session}`, 'Content-Type': 'application/json' },
          body: JSON.stringify({ identityIdentifier: account }),
        });
        if (!response.ok) throw new Error('Host identity endpoint rejected the session.');
        const body: unknown = await response.json();
        if (!body || typeof body !== 'object' || !('identityToken' in body) || typeof body.identityToken !== 'string' || !body.identityToken) throw new Error('Host endpoint must return {identityToken: businessSignedJwt}.');
        cachedToken = body.identityToken;
        return body.identityToken;
      },
      async invalidateIdentityToken() { cachedToken = null; },
    });
  }

  return <SafeAreaView style={styles.screen}><ScrollView contentContainerStyle={styles.content}>
    <Text style={styles.title}>Cekat native push</Text>
    <Text>Real Pushapp and Android Firebase configuration required. iOS native build: {iosDelivery || 'unknown'}; backend ios_delivery selects the provider. This app never navigates from an untrusted push deep link.</Text>
    {!configuration && <Text style={styles.error}>Missing CEKAT_BASE_URL / CEKAT_APP_KEY / CEKAT_SDK_KEY configuration.</Text>}
    <Button title="Initialize" onPress={() => void run(async () => {
      if (!configuration) throw new Error('Missing Cekat configuration in app.config.js.');
      return CekatPush.initialize(configuration);
    })} />
    <Button title="Request notification permission" onPress={() => void run(() => CekatPush.requestNotificationPermission())} />
    <Button title="Refresh device state" onPress={() => void run(() => CekatPush.refresh())} />
    <Button title="Read current state" onPress={() => void run(() => CekatPush.getState())} />
    <Text style={styles.heading}>Activity and attribution</Text>
    <Button title="Track example page" onPress={() => void run(() => CekatPush.trackPage('ExampleHome'))} />
    <Button title="Track example event" onPress={() => void run(() => CekatPush.trackEvent('example_action', { source: 'expo_example' }))} />
    <Button title={`Analytics: ${analyticsEnabled ? 'on' : 'off'}`} onPress={() => void run(async () => {
      await CekatPush.setAnalyticsEnabled(!analyticsEnabled); setAnalyticsEnabled(!analyticsEnabled);
    })} />
    <Button title={`Attribution: ${attributionEnabled ? 'on' : 'off'}`} onPress={() => void run(async () => {
      await CekatPush.setAttributionEnabled(!attributionEnabled); setAttributionEnabled(!attributionEnabled);
    })} />
    <Text style={styles.heading}>Asserted identity</Text>
    <TextInput style={styles.input} placeholder="Display name" value={displayName} onChangeText={setDisplayName} />
    <TextInput style={styles.input} placeholder="Email" autoCapitalize="none" value={email} onChangeText={setEmail} />
    <TextInput style={styles.input} placeholder="E.164 phone" value={phone} onChangeText={setPhone} />
    <Button title="Identify asserted account" onPress={() => void run(async () => {
      if (!displayName || (!email && !phone)) throw new Error('Enter display name and email or phone.');
      return CekatPush.identify(email ? { displayName, email, ...(phone ? { phone } : {}) } : { displayName, phone });
    })} />
    <Text style={styles.heading}>Verified identity</Text>
    <TextInput style={styles.input} placeholder="Stable host account identifier" autoCapitalize="none" value={identityIdentifier} onChangeText={setIdentityIdentifier} />
    <TextInput style={styles.input} placeholder="Host session (memory only)" secureTextEntry autoCapitalize="none" value={hostSession} onChangeText={setHostSession} />
    <Button title="Identify with business-signed token provider" onPress={() => void run(verifiedLogin)} />
    <Button title="Logout (rotate to anonymous)" onPress={() => void run(async () => {
      try { return await CekatPush.logout(); } finally { setHostSession(''); }
    })} />
    <Button title="Unregister (stop enrollment)" onPress={() => void run(() => CekatPush.unregister())} />
    <Text style={styles.heading}>Preferences and host action</Text>
    <TextInput style={styles.input} placeholder="Arbitrary category" value={category} onChangeText={setCategory} />
    <View style={styles.row}>
      <Button title="Opt in" onPress={() => void run(() => CekatPush.setPreferences({ [category]: true }))} />
      <Button title="Opt out" onPress={() => void run(() => CekatPush.setPreferences({ [category]: false }))} />
    </View>
    <Button title="Clear category preferences" onPress={() => void run(() => CekatPush.setPreferences({}))} />
    <TextInput style={styles.input} placeholder="Order number (allowlisted metadata)" value={orderNumber} onChangeText={setOrderNumber} />
    <Button title="Report host action" onPress={() => void run(() => CekatPush.reportAction({ order_number: orderNumber }))} />
    <Text style={styles.heading}>State stream</Text><Text selectable>{JSON.stringify(state, null, 2) || 'Waiting for native state.'}</Text>
    <Text style={styles.heading}>Notification opens (raw; not navigated)</Text><Text selectable>{JSON.stringify(opens, null, 2)}</Text>
    <Text style={styles.heading}>Last result</Text><Text selectable>{result}</Text>
  </ScrollView></SafeAreaView>;
}
const styles = StyleSheet.create({
  screen: { flex: 1, backgroundColor: '#fff' }, content: { padding: 20, gap: 10 },
  title: { fontSize: 24, fontWeight: 'bold' }, heading: { fontSize: 18, fontWeight: '600', marginTop: 14 },
  input: { borderWidth: 1, borderColor: '#888', padding: 10, borderRadius: 6 },
  error: { color: '#b00020' }, row: { flexDirection: 'row', justifyContent: 'space-around' },
});
