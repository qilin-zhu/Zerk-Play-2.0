/// DLNA 设备描述与三份 SCPD。
///
/// 这些 XML 就是「设备的能力说明书」：控制点连上来先读 /dd.xml 找服务位置，
/// 再读各服务的 SCPD 决定能不能调某个动作。少一个动作就等于那件事没得谈，
/// 所以这里按 MediaRenderer:1 的标准动作集写全，宁可多写几个空实现。
///
/// 只做一种播放方式：控制点给 URL，我们把 URL 交给播放器。要转码、要投本地
/// 相册以外的东西都不在范围内，因此 PlayMedia 只报 NETWORK。
library;

import 'xml.dart';

/// 三份 SCPD 的 URL / 控制 URL / 事件 URL。都用绝对路径，控制点会相对 LOCATION 拼。
abstract final class DlnaPaths {
  static const avt = 'urn:schemas-upnp-org:service:AVTransport:1';
  static const rcs = 'urn:schemas-upnp-org:service:RenderingControl:1';
  static const cms = 'urn:schemas-upnp-org:service:ConnectionManager:1';

  static const avtDesc = '/AVTransport.xml';
  static const rcsDesc = '/RenderingControl.xml';
  static const cmsDesc = '/ConnectionManager.xml';

  static const avtControl = '/AVTransport/control';
  static const rcsControl = '/RenderingControl/control';
  static const cmsControl = '/ConnectionManager/control';

  static const avtEvent = '/AVTransport/event';
  static const rcsEvent = '/RenderingControl/event';
  static const cmsEvent = '/ConnectionManager/event';
}

String _service(String type, String id, String desc, String control, String event) =>
    '<service><serviceType>$type</serviceType><serviceId>$id</serviceId>'
    '<SCPDURL>$desc</SCPDURL><controlURL>$control</controlURL><eventSubURL>$event</eventSubURL></service>';

/// 设备描述 XML。
///
/// `location` 只用来拼 `URLBase`——不少老控制点不认 LOCATION 的绝对地址，
/// 只认 `URLBase` + 相对路径，两条都给上最省事。
String buildDeviceDescription({
  required String uuid,
  required String friendlyName,
  required String modelNumber,
  required String location,
}) {
  final base = Uri.parse(location);
  final urlBase = '${base.scheme}://${base.host}:${base.port}';
  final services = [
    _service(DlnaPaths.avt, 'urn:upnp-org:serviceId:AVTransport', DlnaPaths.avtDesc, DlnaPaths.avtControl, DlnaPaths.avtEvent),
    _service(DlnaPaths.rcs, 'urn:upnp-org:serviceId:RenderingControl', DlnaPaths.rcsDesc, DlnaPaths.rcsControl, DlnaPaths.rcsEvent),
    _service(DlnaPaths.cms, 'urn:upnp-org:serviceId:ConnectionManager', DlnaPaths.cmsDesc, DlnaPaths.cmsControl, DlnaPaths.cmsEvent),
  ].join();
  return '<?xml version="1.0" encoding="utf-8"?>\n'
      '<root xmlns="urn:schemas-upnp-org:device-1-0"'
      ' xmlns:dlna="urn:schemas-dlna-org:device-1-0">'
      '<specVersion><major>1</major><minor>0</minor></specVersion>'
      '<URLBase>$urlBase</URLBase>'
      '<device>'
      '<deviceType>urn:schemas-upnp-org:device:MediaRenderer:1</deviceType>'
      '<friendlyName>${xmlEscape(friendlyName)}</friendlyName>'
      '<manufacturer>Zerk</manufacturer>'
      '<manufacturerURL>https://cloud.zerk</manufacturerURL>'
      '<modelDescription>Zerk Play</modelDescription>'
      '<modelName>Zerk Play</modelName>'
      '<modelNumber>${xmlEscape(modelNumber)}</modelNumber>'
      '<serialNumber>${uuid.substring(uuid.length - 12)}</serialNumber>'
      '<UDN>$uuid</UDN>'
      '<dlna:X_DLNADOC>DMR-1.50</dlna:X_DLNADOC>'
      '<serviceList>$services</serviceList>'
      '</device>'
      '</root>';
}

String _arg(String name, String dir, String stateVar) =>
    '<argument><name>$name</name><direction>$dir</direction><relatedStateVariable>$stateVar</relatedStateVariable></argument>';

String _action(String name, String args) => args.isEmpty ? '<action><name>$name</name></action>' : '<action><name>$name</name><argumentList>$args</argumentList></action>';

String _var(String name, String type, String values, {bool send = true}) =>
    '<stateVariable sendEvents="${send ? 'yes' : 'no'}"><name>$name</name><dataType>$type</dataType>'
    '${values.isEmpty ? '' : '<allowedValueList>$values</allowedValueList>'}</stateVariable>';

String _v(String v) => '<allowedValue>$v</allowedValue>';

/// AVTransport 服务描述。
String avTransportScpd() {
  final actions = [
    _action('SetAVTransportURI', _arg('InstanceID', 'in', 'A_ARG_TYPE_InstanceID') + _arg('CurrentURI', 'in', 'AVTransportURI') + _arg('CurrentURIMetaData', 'in', 'AVTransportURIMetaData')),
    _action('SetNextAVTransportURI', _arg('InstanceID', 'in', 'A_ARG_TYPE_InstanceID') + _arg('NextURI', 'in', 'NextAVTransportURI') + _arg('NextURIMetaData', 'in', 'NextAVTransportURIMetaData')),
    _action('GetMediaInfo', [
      _arg('InstanceID', 'in', 'A_ARG_TYPE_InstanceID'),
      _arg('NrTracks', 'out', 'NumberOfTracks'),
      _arg('MediaDuration', 'out', 'CurrentMediaDuration'),
      _arg('CurrentURI', 'out', 'AVTransportURI'),
      _arg('CurrentURIMetaData', 'out', 'AVTransportURIMetaData'),
      _arg('NextURI', 'out', 'NextAVTransportURI'),
      _arg('NextURIMetaData', 'out', 'NextAVTransportURIMetaData'),
      _arg('PlayMedium', 'out', 'PlaybackStorageMedium'),
      _arg('RecordMedium', 'out', 'RecordStorageMedium'),
      _arg('WriteStatus', 'out', 'RecordMediumWriteStatus'),
    ].join()),
    _action('GetTransportInfo', _arg('InstanceID', 'in', 'A_ARG_TYPE_InstanceID') + _arg('CurrentTransportState', 'out', 'TransportState') + _arg('CurrentTransportStatus', 'out', 'TransportStatus') + _arg('CurrentSpeed', 'out', 'TransportPlaySpeed')),
    _action('GetPositionInfo', [
      _arg('InstanceID', 'in', 'A_ARG_TYPE_InstanceID'),
      _arg('Track', 'out', 'CurrentTrack'),
      _arg('TrackDuration', 'out', 'CurrentTrackDuration'),
      _arg('TrackMetaData', 'out', 'CurrentTrackMetaData'),
      _arg('TrackURI', 'out', 'CurrentTrackURI'),
      _arg('RelTime', 'out', 'RelativeTimePosition'),
      _arg('AbsTime', 'out', 'AbsoluteTimePosition'),
      _arg('RelCount', 'out', 'RelativeCounterPosition'),
      _arg('AbsCount', 'out', 'AbsoluteCounterPosition'),
    ].join()),
    _action('GetDeviceCapabilities', _arg('InstanceID', 'in', 'A_ARG_TYPE_InstanceID') + _arg('PlayMedia', 'out', 'PossiblePlaybackStorageMedia') + _arg('RecMedia', 'out', 'PossibleRecordStorageMedia') + _arg('RecQualityModes', 'out', 'PossibleRecordQualityModes')),
    _action('GetTransportSettings', _arg('InstanceID', 'in', 'A_ARG_TYPE_InstanceID') + _arg('PlayMode', 'out', 'CurrentPlayMode') + _arg('RecQualityMode', 'out', 'CurrentRecordQualityMode')),
    _action('GetCurrentTransportActions', _arg('InstanceID', 'in', 'A_ARG_TYPE_InstanceID') + _arg('Actions', 'out', 'CurrentTransportActions')),
    _action('Stop', _arg('InstanceID', 'in', 'A_ARG_TYPE_InstanceID')),
    _action('Play', _arg('InstanceID', 'in', 'A_ARG_TYPE_InstanceID') + _arg('Speed', 'in', 'TransportPlaySpeed')),
    _action('Pause', _arg('InstanceID', 'in', 'A_ARG_TYPE_InstanceID')),
    _action('Seek', _arg('InstanceID', 'in', 'A_ARG_TYPE_InstanceID') + _arg('Unit', 'in', 'A_ARG_TYPE_SeekMode') + _arg('Target', 'in', 'A_ARG_TYPE_SeekTarget')),
    _action('Next', _arg('InstanceID', 'in', 'A_ARG_TYPE_InstanceID')),
    _action('Previous', _arg('InstanceID', 'in', 'A_ARG_TYPE_InstanceID')),
    _action('SetPlayMode', _arg('InstanceID', 'in', 'A_ARG_TYPE_InstanceID') + _arg('NewPlayMode', 'in', 'CurrentPlayMode')),
  ].join();
  final states = [
    _var('TransportState', 'string', _v('STOPPED') + _v('PAUSED_PLAYBACK') + _v('PLAYING') + _v('TRANSITIONING') + _v('NO_MEDIA_PRESENT')),
    _var('TransportStatus', 'string', _v('OK') + _v('ERROR_OCCURRED')),
    _var('TransportPlaySpeed', 'string', _v('1')),
    _var('PlaybackStorageMedium', 'string', _v('NONE') + _v('NETWORK')),
    _var('RecordStorageMedium', 'string', _v('NOT_IMPLEMENTED')),
    _var('RecordMediumWriteStatus', 'string', _v('NOT_IMPLEMENTED')),
    _var('PossiblePlaybackStorageMedia', 'string', ''),
    _var('PossibleRecordStorageMedia', 'string', ''),
    _var('PossibleRecordQualityModes', 'string', ''),
    _var('CurrentPlayMode', 'string', _v('NORMAL')),
    _var('CurrentRecordQualityMode', 'string', _v('NOT_IMPLEMENTED')),
    _var('NumberOfTracks', 'ui4', ''),
    _var('CurrentTrack', 'ui4', ''),
    _var('CurrentMediaDuration', 'string', ''),
    _var('CurrentTrackDuration', 'string', ''),
    _var('AVTransportURI', 'string', ''),
    _var('AVTransportURIMetaData', 'string', ''),
    _var('NextAVTransportURI', 'string', ''),
    _var('NextAVTransportURIMetaData', 'string', ''),
    _var('CurrentTrackURI', 'string', ''),
    _var('CurrentTrackMetaData', 'string', ''),
    _var('RelativeTimePosition', 'string', ''),
    _var('AbsoluteTimePosition', 'string', ''),
    _var('RelativeCounterPosition', 'i4', ''),
    _var('AbsoluteCounterPosition', 'i4', ''),
    _var('CurrentTransportActions', 'string', ''),
    _var('A_ARG_TYPE_InstanceID', 'ui4', ''),
    _var('A_ARG_TYPE_SeekMode', 'string', _v('REL_TIME') + _v('ABS_TIME') + _v('TRACK_NR')),
    _var('A_ARG_TYPE_SeekTarget', 'string', ''),
  ].join();
  return _scpd(actions, states);
}

/// RenderingControl 服务描述。
String renderingControlScpd() {
  final actions = [
    _action('GetVolume', _arg('InstanceID', 'in', 'A_ARG_TYPE_InstanceID') + _arg('Channel', 'in', 'A_ARG_TYPE_Channel') + _arg('CurrentVolume', 'out', 'Volume')),
    _action('SetVolume', _arg('InstanceID', 'in', 'A_ARG_TYPE_InstanceID') + _arg('Channel', 'in', 'A_ARG_TYPE_Channel') + _arg('DesiredVolume', 'in', 'Volume')),
    _action('GetMute', _arg('InstanceID', 'in', 'A_ARG_TYPE_InstanceID') + _arg('Channel', 'in', 'A_ARG_TYPE_Channel') + _arg('CurrentMute', 'out', 'Mute')),
    _action('SetMute', _arg('InstanceID', 'in', 'A_ARG_TYPE_InstanceID') + _arg('Channel', 'in', 'A_ARG_TYPE_Channel') + _arg('DesiredMute', 'in', 'Mute')),
    _action('ListPresets', _arg('InstanceID', 'in', 'A_ARG_TYPE_InstanceID') + _arg('CurrentPresetNameList', 'out', 'PresetNameList')),
    _action('SelectPreset', _arg('InstanceID', 'in', 'A_ARG_TYPE_InstanceID') + _arg('PresetName', 'in', 'PresetName')),
  ].join();
  final states = [
    _var('Volume', 'ui2', ''),
    _var('Mute', 'boolean', ''),
    _var('A_ARG_TYPE_Channel', 'string', _v('Master')),
    _var('A_ARG_TYPE_InstanceID', 'ui4', ''),
    _var('PresetNameList', 'string', ''),
    _var('PresetName', 'string', _v('FactoryDefaults')),
  ].join();
  return _scpd(actions, states);
}

/// ConnectionManager 服务描述。
String connectionManagerScpd() {
  final actions = [
    _action('GetProtocolInfo', _arg('Source', 'out', 'SourceProtocolInfo') + _arg('Sink', 'out', 'SinkProtocolInfo')),
    _action('GetCurrentConnectionIDs', _arg('ConnectionIDs', 'out', 'CurrentConnectionIDs')),
    _action(
      'GetCurrentConnectionInfo',
      _arg('ConnectionID', 'in', 'A_ARG_TYPE_ConnectionID') +
          _arg('RcsID', 'out', 'A_ARG_TYPE_RcsID') +
          _arg('AVTransportID', 'out', 'A_ARG_TYPE_AVTransportID') +
          _arg('ProtocolInfo', 'out', 'A_ARG_TYPE_ProtocolInfo') +
          _arg('PeerConnectionManager', 'out', 'A_ARG_TYPE_ConnectionManager') +
          _arg('PeerConnectionID', 'out', 'A_ARG_TYPE_ConnectionID') +
          _arg('Direction', 'out', 'A_ARG_TYPE_Direction') +
          _arg('Status', 'out', 'A_ARG_TYPE_ConnectionStatus'),
    ),
  ].join();
  final states = [
    _var('SourceProtocolInfo', 'string', ''),
    _var('SinkProtocolInfo', 'string', ''),
    _var('CurrentConnectionIDs', 'string', ''),
    _var('A_ARG_TYPE_ConnectionStatus', 'string', _v('OK') + _v('ContentFormatMismatch') + _v('Unknown')),
    _var('A_ARG_TYPE_ConnectionManager', 'string', ''),
    _var('A_ARG_TYPE_Direction', 'string', _v('Input') + _v('Output')),
    _var('A_ARG_TYPE_ProtocolInfo', 'string', ''),
    _var('A_ARG_TYPE_ConnectionID', 'i4', ''),
    _var('A_ARG_TYPE_AVTransportID', 'i4', ''),
    _var('A_ARG_TYPE_RcsID', 'i4', ''),
  ].join();
  return _scpd(actions, states);
}

String _scpd(String actions, String states) => '<?xml version="1.0" encoding="utf-8"?>\n'
    '<scpd xmlns="urn:schemas-upnp-org:service-1-0">'
    '<specVersion><major>1</major><minor>0</minor></specVersion>'
    '<actionList>$actions</actionList>'
    '<serviceStateTable>$states</serviceStateTable>'
    '</scpd>';
