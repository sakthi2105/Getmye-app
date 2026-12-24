import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter_application_1/homed.dart';
import 'api_config.dart';
import 'theme/app_theme.dart';
import 'ppp.dart';

class DeliveryPersonDetailsPage extends StatefulWidget {
  const DeliveryPersonDetailsPage({super.key});

  @override
  State<DeliveryPersonDetailsPage> createState() =>
      _DeliveryPersonDetailsPageState();
}

class _DeliveryPersonDetailsPageState
    extends State<DeliveryPersonDetailsPage> {
  final _formKey = GlobalKey<FormState>();

  // Text controllers
  final nameController = TextEditingController();
  final phoneController = TextEditingController();
  final passwordController = TextEditingController();
  final emailController = TextEditingController();
  final addressController = TextEditingController();
  final aadhaarController = TextEditingController();
  final pancardController = TextEditingController();
  final bankAccountController = TextEditingController();
  final bankNameController = TextEditingController();
  final branchController = TextEditingController();
  final ifscController = TextEditingController();
  final micrController = TextEditingController();

  // Images
  File? aadhaarImage;
  File? personImage;
  File? pancardImage;

  final ImagePicker _picker = ImagePicker();
  bool _isSubmitting = false;
  bool _triedSubmit = false;
  String _selectedTimeSlot = "10:00 AM";

  Future<void> _pickImage(String type) async {
    final XFile? image = await _picker.pickImage(
      source: ImageSource.gallery,
      maxWidth: 1200,
      maxHeight: 1200,
      imageQuality: 70,
    );
    if (image != null) {
      setState(() {
        if (type == 'aadhaar') aadhaarImage = File(image.path);
        else if (type == 'person') personImage = File(image.path);
        else if (type == 'pancard') pancardImage = File(image.path);
      });
    }
  }

  List<String> _getValidationErrors() {
    final errors = <String>[];
    if (nameController.text.trim().isEmpty) errors.add("Name");
    final phone = phoneController.text.trim();
    if (!RegExp(r'^\d{10}$').hasMatch(phone)) errors.add("Phone Number (10 digits)");
    final email = emailController.text.trim();
    if (email.isEmpty || !email.contains('@') || !email.contains('.')) {
      errors.add("Valid Email");
    }
    if (addressController.text.trim().isEmpty) errors.add("Address");
    final aadhaar = aadhaarController.text.trim();
    if (!RegExp(r'^\d{12}$').hasMatch(aadhaar)) errors.add("Aadhaar Number (12 digits)");
    final pan = pancardController.text.trim();
    if (!RegExp(r'^[A-Za-z0-9]{10}$').hasMatch(pan)) errors.add("PAN Card Number (10 characters)");
    if (aadhaarImage == null) errors.add("Aadhaar Photo");
    if (pancardImage == null) errors.add("PAN Card Photo");
    if (personImage == null) errors.add("Person Photo");
    if (bankAccountController.text.trim().isEmpty) errors.add("Bank Account Number");
    if (bankNameController.text.trim().isEmpty) errors.add("Bank Name");
    if (branchController.text.trim().isEmpty) errors.add("Branch");
    if (ifscController.text.trim().isEmpty) errors.add("IFSC Code");
    if (micrController.text.trim().isEmpty) errors.add("MICR Code");
    return errors;
  }

  bool isFormValid() => _getValidationErrors().isEmpty;

  Future<void> _onConfirmPressed() async {
    setState(() => _triedSubmit = true);
    _formKey.currentState?.validate();
    final errors = _getValidationErrors();
    if (errors.isNotEmpty) {
      ScaffoldMessenger.of(context).hideCurrentSnackBar();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text("Please fill/fix: ${errors.join(', ')}"),
          backgroundColor: AppColors.danger,
          duration: const Duration(seconds: 4),
        ),
      );
      return;
    }

    final success = await _submitToBackend();
    if (success && mounted) {
      final prefs = await SharedPreferences.getInstance();
      final dpId = prefs.getString('d_id') ?? '';
      Navigator.pushAndRemoveUntil(
        context,
        MaterialPageRoute(
          builder: (_) => PartnerApprovalWaitingPage(
            dpId: dpId,
            partnerName: nameController.text.trim(),
            mobileNumber: phoneController.text.trim(),
          ),
        ),
        (route) => false,
      );
    }
  }

  Future<bool> _submitToBackend() async {
    setState(() => _isSubmitting = true);
    var uri = ApiConfig.partnerAdd;
    var request = http.MultipartRequest('POST', uri);

    // Add text fields
    request.fields['mobile_number'] = phoneController.text.trim();
    request.fields['password'] = passwordController.text.trim().isNotEmpty ? passwordController.text.trim() : '123456';
    request.fields['name'] = nameController.text.trim();
    request.fields['email'] = emailController.text.trim();
    request.fields['address'] = addressController.text.trim();
    request.fields['aadhar_number'] = aadhaarController.text.trim();
    request.fields['pancard_number'] = pancardController.text.trim();
    request.fields['know_your_partner_status'] = 'pending';
    request.fields['dp_status'] = 'offline';
    request.fields['bank_name'] = bankNameController.text.trim();
    request.fields['branch_name'] = branchController.text.trim();
    request.fields['bank_account_number'] = bankAccountController.text.trim();
    request.fields['ifsc_code'] = ifscController.text.trim();
    request.fields['micr_code'] = micrController.text.trim();
    request.fields['linked_number'] = phoneController.text.trim();
    request.fields['verification_time_slot'] = _selectedTimeSlot;

    // Add files
    if (personImage != null) {
      request.files.add(await http.MultipartFile.fromPath('personImage', personImage!.path));
    }
    if (aadhaarImage != null) {
      request.files.add(await http.MultipartFile.fromPath('aadhaarImage', aadhaarImage!.path));
    }
    if (pancardImage != null) {
      request.files.add(await http.MultipartFile.fromPath('pancardImage', pancardImage!.path));
    }

    try {
      var streamedResponse = await request.send();
      var response = await http.Response.fromStream(streamedResponse);

      if (response.statusCode == 200) {
        final prefs = await SharedPreferences.getInstance();
        // Clear all old stale cache completely for fresh partner session
        await prefs.clear();

        String dpId = 'DP001';
        String? photoUrl;
        try {
          final data = jsonDecode(response.body);
          if (data['dp_id'] != null) dpId = data['dp_id'].toString();
          final rawPhoto = data['photo_url'] ?? data['profile_picture'];
          if (rawPhoto != null && rawPhoto.toString().trim().isNotEmpty) {
            photoUrl = rawPhoto.toString().trim();
          }
        } catch (_) {}

        await prefs.setString('d_id', dpId);
        await prefs.setString('active_order_partner_id', dpId);
        if (photoUrl != null && photoUrl.isNotEmpty) {
          await prefs.setString('d_photo_url', photoUrl);
          await prefs.setString('partner_photo_url', photoUrl);
          await prefs.setString('active_order_partner_pic_url', photoUrl);
          await prefs.setString('active_order_partner_pic', photoUrl);
        }
        await prefs.setString('d_name', nameController.text.trim());
        await prefs.setString('d_phone', phoneController.text.trim());
        await prefs.setString('d_email', emailController.text.trim());
        await prefs.setString('d_address', addressController.text.trim());
        await prefs.setString('d_bank_name', bankNameController.text.trim());
        await prefs.setString('d_bank_account', bankAccountController.text.trim());
        await prefs.setString('d_bank_ifsc', ifscController.text.trim());
        await prefs.setString('d_bank_branch', branchController.text.trim());
        await prefs.setBool('d_is_online', false);
        await prefs.setBool('is_logged_in', false);
        await prefs.setString('account_type', 'partner');
        if (personImage != null) {
          await prefs.setString('d_profile_image', personImage!.path);
        }

        if (mounted) {
          setState(() => _isSubmitting = false);
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('Registration successful! Registered delivery person details saved.'),
              backgroundColor: AppColors.primaryDark,
            ),
          );
        }
        return true;
      } else {
        String errMsg = response.statusCode == 413
            ? 'Selected images are too large (413). Please re-select your photos and try again.'
            : 'Upload failed: ${response.statusCode}';
        try {
          final data = jsonDecode(response.body);
          if (data['message'] != null) errMsg = data['message'];
          if (data['error'] != null) errMsg = data['error'];
        } catch (_) {}
        if (mounted) {
          setState(() => _isSubmitting = false);
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(errMsg), backgroundColor: AppColors.danger),
          );
        }
        return false;
      }
    } catch (e) {
      if (mounted) {
        setState(() => _isSubmitting = false);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Error: $e'), backgroundColor: AppColors.danger),
        );
      }
      return false;
    }
  }

  Widget _buildEditableField(
    String label,
    TextEditingController controller, {
    int? maxLength,
    TextInputType? keyboardType,
    String? Function(String?)? validator,
  }) {
    return Padding(
      padding: const EdgeInsets.all(10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
          const SizedBox(height: 5),
          TextFormField(
            controller: controller,
            keyboardType: keyboardType ?? TextInputType.text,
            maxLength: maxLength,
            autovalidateMode: AutovalidateMode.onUserInteraction,
            validator: validator ??
                (val) {
                  if (val == null || val.trim().isEmpty) {
                    return '$label is required';
                  }
                  return null;
                },
            decoration: const InputDecoration(
              border: OutlineInputBorder(),
              counterText: "", // hide default counter
            ),
            onChanged: (_) => setState(() {}),
          ),
        ],
      ),
    );
  }

  Widget _buildImagePicker(String title, File? imageFile, String type) {
    final bool showMissingError = _triedSubmit && imageFile == null;
    return Padding(
      padding: const EdgeInsets.all(10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(title, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
              if (showMissingError) ...[
                const SizedBox(width: 8),
                const Text(
                  "(Required)",
                  style: TextStyle(color: AppColors.danger, fontSize: 13, fontWeight: FontWeight.w600),
                ),
              ],
            ],
          ),
          const SizedBox(height: 10),
          GestureDetector(
            onTap: () => _pickImage(type),
            child: Container(
              height: 200,
              width: double.infinity,
              decoration: BoxDecoration(
                border: Border.all(
                  color: showMissingError ? AppColors.danger : Colors.black12,
                  width: showMissingError ? 1.5 : 1,
                ),
                borderRadius: BorderRadius.circular(8),
              ),
              child: imageFile != null
                  ? ClipRRect(
                      borderRadius: BorderRadius.circular(8),
                      child: Image.file(imageFile, fit: BoxFit.cover),
                    )
                  : Center(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(
                            Icons.camera_alt,
                            size: 50,
                            color: showMissingError ? AppColors.danger : Colors.grey,
                          ),
                          const SizedBox(height: 10),
                          Text(
                            showMissingError ? "Tap to upload $title" : "Tap to upload",
                            style: TextStyle(color: showMissingError ? AppColors.danger : Colors.grey),
                          ),
                        ],
                      ),
                    ),
            ),
          ),
          const Divider(),
        ],
      ),
    );
  }

  void _showConfirmationDialog() {
    showDialog(
      context: context,
      builder: (dialogCtx) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          title: const Text("Confirm Details", style: TextStyle(fontWeight: FontWeight.bold)),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  "Please select a time slot and read instructions before confirming.",
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 14, color: AppColors.textSecondary),
                ),
                const SizedBox(height: 15),
                DropdownButtonFormField<String>(
                  value: _selectedTimeSlot,
                  isExpanded: true,
                  decoration: InputDecoration(
                    labelText: "Select a Time Slot",
                    border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
                  ),
                  items: const [
                    DropdownMenuItem(value: "10:00 AM", child: Text("10:00 AM")),
                    DropdownMenuItem(value: "12:00 PM", child: Text("12:00 PM")),
                    DropdownMenuItem(value: "3:00 PM", child: Text("3:00 PM")),
                    DropdownMenuItem(value: "6:00 PM", child: Text("6:00 PM")),
                  ],
                  onChanged: (val) {
                    if (val != null) {
                      setDialogState(() => _selectedTimeSlot = val);
                      setState(() => _selectedTimeSlot = val);
                    }
                  },
                ),
                const SizedBox(height: 12),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: AppColors.background,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: AppColors.border),
                  ),
                  child: const Text(
                    "Instructions:\n1. Ensure all details are correct.\n2. Carry Aadhaar & PAN card.\n3. Arrive on time for verification.",
                    style: TextStyle(fontSize: 13, height: 1.4, color: AppColors.textPrimary),
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              child: const Text("Cancel"),
              onPressed: () => Navigator.pop(dialogCtx),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: AppColors.primary,
                foregroundColor: Colors.white,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
              ),
              child: const Text("Submit"),
              onPressed: () async {
                Navigator.pop(dialogCtx);
                final success = await _submitToBackend();
                if (success && mounted) {
                  Navigator.pushAndRemoveUntil(
                    context,
                    MaterialPageRoute(builder: (_) => const DeliveryHomePage()),
                    (route) => false,
                  );
                }
              },
            ),
          ],
        ),
      ),
    );
  }

  void _handleBackNavigation() {
    if (Navigator.canPop(context)) {
      Navigator.pop(context);
    } else {
      Navigator.pushAndRemoveUntil(
        context,
        MaterialPageRoute(builder: (_) => const HomePage()),
        (route) => false,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop) return;
        _handleBackNavigation();
      },
      child: Scaffold(
        backgroundColor: AppColors.background,
        body: Form(
          key: _formKey,
          child: CustomScrollView(
            slivers: [
              SliverAppBar(
                backgroundColor: Colors.white,
                pinned: true,
                floating: true,
                elevation: 0,
                iconTheme: const IconThemeData(color: AppColors.textPrimary),
                title: const Text(
                  "Delivery Partner Details",
                  style: TextStyle(color: AppColors.textPrimary, fontWeight: FontWeight.bold),
                ),
                leading: IconButton(
                  icon: const Icon(Icons.arrow_back),
                  onPressed: _handleBackNavigation,
                ),
              ),
            SliverList(
              delegate: SliverChildListDelegate([
                _buildEditableField("Name", nameController),
                _buildEditableField(
                  "Phone Number",
                  phoneController,
                  maxLength: 10,
                  keyboardType: TextInputType.phone,
                  validator: (val) {
                    final v = (val ?? '').trim();
                    if (!RegExp(r'^\d{10}$').hasMatch(v)) {
                      return 'Enter a valid 10-digit phone number';
                    }
                    return null;
                  },
                ),
                _buildEditableField(
                  "Set Password",
                  passwordController,
                  validator: (_) => null,
                ),
                _buildEditableField(
                  "Email",
                  emailController,
                  keyboardType: TextInputType.emailAddress,
                  validator: (val) {
                    final v = (val ?? '').trim();
                    if (v.isEmpty || !v.contains('@') || !v.contains('.')) {
                      return 'Enter a valid email address';
                    }
                    return null;
                  },
                ),
                _buildEditableField("Address", addressController),
                _buildEditableField(
                  "Aadhaar Number",
                  aadhaarController,
                  maxLength: 12,
                  keyboardType: TextInputType.number,
                  validator: (val) {
                    final v = (val ?? '').trim();
                    if (!RegExp(r'^\d{12}$').hasMatch(v)) {
                      return 'Enter a valid 12-digit Aadhaar number';
                    }
                    return null;
                  },
                ),
                _buildEditableField(
                  "PAN Card Number",
                  pancardController,
                  maxLength: 10,
                  keyboardType: TextInputType.text,
                  validator: (val) {
                    final v = (val ?? '').trim();
                    if (!RegExp(r'^[A-Za-z0-9]{10}$').hasMatch(v)) {
                      return 'Enter a valid 10-character PAN number';
                    }
                    return null;
                  },
                ),
                _buildImagePicker("Aadhaar Photo", aadhaarImage, 'aadhaar'),
                _buildImagePicker("PAN Card Photo", pancardImage, 'pancard'),
                _buildImagePicker("Person Photo", personImage, 'person'),
                const Divider(thickness: 1),
              ]),
            ),
            SliverToBoxAdapter(
              child: Container(
                width: double.infinity,
                color: AppColors.primaryLight,
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                child: const Text(
                  "Bank Details",
                  style: TextStyle(color: AppColors.primaryDark, fontWeight: FontWeight.bold, fontSize: 16),
                ),
              ),
            ),
            SliverList(
              delegate: SliverChildListDelegate([
                _buildEditableField("Bank Account Number", bankAccountController),
                _buildEditableField("Bank Name", bankNameController),
                _buildEditableField("Branch", branchController),
                _buildEditableField("IFSC Code", ifscController),
                _buildEditableField("MICR Code", micrController),
              ]),
            ),
          ],
        ),
      ),
      bottomNavigationBar: SafeArea(
        top: false,
        child: Container(
          padding: const EdgeInsets.all(16),
          decoration: const BoxDecoration(
            color: Colors.white,
            border: Border(top: BorderSide(color: AppColors.border)),
          ),
          child: ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: isFormValid() && !_isSubmitting ? AppColors.primary : Colors.grey.shade400,
              foregroundColor: Colors.white,
              padding: const EdgeInsets.symmetric(vertical: 15),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
              elevation: 0,
            ),
            onPressed: _isSubmitting ? null : _onConfirmPressed,
            child: _isSubmitting
                ? const SizedBox(
                    height: 20,
                    width: 20,
                    child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                  )
                : const Text(
                    "Confirm",
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: Colors.white),
                  ),
          ),
        ),
      ),
    ),
  );
}
}

class PartnerApprovalWaitingPage extends StatefulWidget {
  final String dpId;
  final String partnerName;
  final String mobileNumber;

  const PartnerApprovalWaitingPage({
    super.key,
    required this.dpId,
    required this.partnerName,
    required this.mobileNumber,
  });

  @override
  State<PartnerApprovalWaitingPage> createState() =>
      _PartnerApprovalWaitingPageState();
}

class _PartnerApprovalWaitingPageState
    extends State<PartnerApprovalWaitingPage> {
  bool _isChecking = false;
  String _statusMessage = 'Pending Admin Approval';

  Future<void> _checkApprovalStatus() async {
    if (widget.dpId.isEmpty) return;
    setState(() => _isChecking = true);
    try {
      String status = '';
      final res = await http
          .get(ApiConfig.partnerById(widget.dpId))
          .timeout(const Duration(seconds: 8));
      if (res.statusCode == 200) {
        final data = jsonDecode(res.body);
        status = (data['know_your_partner_status'] ?? '').toString().toLowerCase().trim();
      }
      if (status.isEmpty) {
        final kycRes = await http
            .get(ApiConfig.partnerKycDetails(widget.dpId))
            .timeout(const Duration(seconds: 8));
        if (kycRes.statusCode == 200) {
          final decoded = jsonDecode(kycRes.body);
          if (decoded is List && decoded.isNotEmpty && decoded[0] is Map) {
            status = (decoded[0]['know_your_partner_status'] ?? '').toString().toLowerCase().trim();
          } else if (decoded is Map) {
            status = (decoded['know_your_partner_status'] ?? '').toString().toLowerCase().trim();
          }
        }
      }
      if (status == 'completed' || status == 'approved') {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setBool('is_logged_in', true);
        await prefs.setString('account_type', 'partner');
        if (!mounted) return;
        Navigator.pushAndRemoveUntil(
          context,
          MaterialPageRoute(builder: (_) => const DeliveryHomePage()),
          (route) => false,
        );
        return;
      } else if (status == 'rejected') {
        if (mounted) {
          setState(() => _statusMessage = 'Registration Rejected by Admin');
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('Your registration was rejected by Admin.'),
              backgroundColor: AppColors.danger,
            ),
          );
        }
        return;
      }
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Still waiting for Admin approval.'),
            backgroundColor: AppColors.primaryDark,
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Unable to check status: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _isChecking = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.background,
      appBar: AppBar(
        backgroundColor: Colors.white,
        elevation: 0,
        automaticallyImplyLeading: false,
        title: const Text(
          'Registration Submitted',
          style: TextStyle(color: AppColors.textPrimary, fontWeight: FontWeight.bold),
        ),
      ),
      body: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 440),
            child: Container(
              padding: const EdgeInsets.all(24),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(20),
                border: Border.all(color: AppColors.border),
                boxShadow: const [
                  BoxShadow(
                    color: Color(0x0A000000),
                    blurRadius: 16,
                    offset: Offset(0, 6),
                  ),
                ],
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    padding: const EdgeInsets.all(18),
                    decoration: BoxDecoration(
                      color: AppColors.primaryLight,
                      shape: BoxShape.circle,
                    ),
                    child: const Icon(
                      Icons.hourglass_top_rounded,
                      size: 48,
                      color: AppColors.primaryDark,
                    ),
                  ),
                  const SizedBox(height: 18),
                  Text(
                    _statusMessage,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      fontSize: 20,
                      fontWeight: FontWeight.w800,
                      color: AppColors.textPrimary,
                    ),
                  ),
                  const SizedBox(height: 12),
                  const Text(
                    'Our admin team will contact you soon to approve your registration.',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                      color: AppColors.primaryDark,
                      height: 1.45,
                    ),
                  ),
                  const SizedBox(height: 8),
                  const Text(
                    'Please wait while we review your documents. Once approved, you can log in and start accepting deliveries.',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 13,
                      color: AppColors.textSecondary,
                      height: 1.45,
                    ),
                  ),
                  if (widget.dpId.isNotEmpty || widget.partnerName.isNotEmpty) ...[
                    const SizedBox(height: 18),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: AppColors.background,
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: AppColors.border),
                      ),
                      child: Column(
                        children: [
                          if (widget.partnerName.isNotEmpty)
                            Text(
                              widget.partnerName,
                              style: const TextStyle(
                                fontWeight: FontWeight.w700,
                                fontSize: 14,
                                color: AppColors.textPrimary,
                              ),
                            ),
                          if (widget.dpId.isNotEmpty)
                            Text(
                              'Partner ID: ${widget.dpId}',
                              style: const TextStyle(
                                fontSize: 12,
                                color: AppColors.textSecondary,
                              ),
                            ),
                          if (widget.mobileNumber.isNotEmpty)
                            Text(
                              'Mobile: ${widget.mobileNumber}',
                              style: const TextStyle(
                                fontSize: 12,
                                color: AppColors.textSecondary,
                              ),
                            ),
                        ],
                      ),
                    ),
                  ],
                  const SizedBox(height: 22),
                  SizedBox(
                    width: double.infinity,
                    child: ElevatedButton.icon(
                      onPressed: _isChecking ? null : _checkApprovalStatus,
                      style: ElevatedButton.styleFrom(
                        backgroundColor: AppColors.primary,
                        foregroundColor: Colors.white,
                        padding: const EdgeInsets.symmetric(vertical: 14),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                      ),
                      icon: _isChecking
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: Colors.white,
                              ),
                            )
                          : const Icon(Icons.refresh_rounded),
                      label: const Text(
                        'Check Approval Status',
                        style: TextStyle(fontWeight: FontWeight.bold, fontSize: 15),
                      ),
                    ),
                  ),
                  const SizedBox(height: 10),
                  SizedBox(
                    width: double.infinity,
                    child: OutlinedButton(
                      onPressed: () {
                        Navigator.pushAndRemoveUntil(
                          context,
                          MaterialPageRoute(builder: (_) => const HomePage()),
                          (route) => false,
                        );
                      },
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(vertical: 14),
                        side: const BorderSide(color: AppColors.border),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                      ),
                      child: const Text(
                        'Back to Home',
                        style: TextStyle(
                          fontWeight: FontWeight.w700,
                          color: AppColors.textPrimary,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
